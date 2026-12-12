//! Replayable Metal pipeline descriptions. A title owns its catalog directory.
//! Records refer to shared shader containers by full digest, never by guest addresses.
use super::pipeline::{Description, Graphics, Kind};
use super::rootsig::Layout;
use crate::pipeline::Shader;
use std::collections::{HashMap, HashSet};
use std::fs::{self, File, OpenOptions};
use std::io::{self, BufReader, BufWriter, Read, Seek, SeekFrom, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::FileExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

pub(super) mod float_bits {
    use serde::{Deserialize, Deserializer, Serializer};
    pub fn serialize<S: Serializer>(v: &f32, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_u32(v.to_bits())
    }
    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<f32, D::Error> {
        Ok(f32::from_bits(u32::deserialize(d)?))
    }
}

const FILE: &str = "recipes-v1.bin";
const HEADER: u64 = 36; // BLAKE3 + little-endian u32 length
const MAX_RECIPE: u32 = 8 << 20;
const STAGES: [&str; 8] = [
    "vertex",
    "pixel",
    "domain",
    "hull",
    "geometry",
    "compute",
    "amplification",
    "mesh",
];

/// Adjacent recipes often share a vertex or pixel stage. Each replay worker
/// retains at most 8 MiB and never shares a lock with another worker.
#[derive(Default)]
struct ReplayStages {
    slots: [Option<(blake3::Hash, Arc<Vec<u8>>)>; 32],
}

impl ReplayStages {
    fn get(
        &mut self,
        digest: blake3::Hash,
        read: impl FnOnce() -> io::Result<Vec<u8>>,
    ) -> Result<Arc<Vec<u8>>, String> {
        let slot = &mut self.slots[digest.as_bytes()[0] as usize % 32];
        if let Some((key, bytes)) = slot {
            if *key == digest {
                return Ok(bytes.clone());
            }
        }
        let bytes = Arc::new(read().map_err(|e| format!("shader {digest}: {e}"))?);
        if blake3::hash(&bytes) != digest {
            return Err(format!("shader {digest}: checksum mismatch"));
        }
        if bytes.len() <= 256 * 1024 {
            *slot = Some((digest, bytes.clone()));
        }
        Ok(bytes)
    }
}

struct Catalog {
    dir: PathBuf,
    file: File,
    offsets: HashMap<blake3::Hash, (u64, u32)>,
    stored_shaders: HashSet<blake3::Hash>,
}

impl Catalog {
    fn open(dir: &Path) -> io::Result<Self> {
        fs::create_dir_all(dir)?;
        let mut file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(dir.join(FILE))?;
        // The descriptor owns the lock until drop (also after a crash).
        if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
            return Err(io::Error::last_os_error());
        }
        let end = file.metadata()?.len();
        let mut offsets = HashMap::new();
        let mut pos = 0;
        let mut reader = BufReader::new(&mut file);
        while end - pos >= HEADER {
            let mut header = [0u8; HEADER as usize];
            reader.read_exact(&mut header)?;
            let key = blake3::Hash::from_bytes(header[..32].try_into().unwrap());
            let len = u32::from_le_bytes(header[32..].try_into().unwrap());
            if len == 0 || len > MAX_RECIPE {
                return Err(io::Error::other("invalid pipeline catalog record length"));
            }
            if end - pos - HEADER < u64::from(len) {
                break;
            }
            offsets.insert(key, (pos + HEADER, len));
            reader.seek_relative(i64::from(len))?;
            pos += HEADER + u64::from(len);
        }
        drop(reader);
        if pos < end {
            file.set_len(pos)?;
        } // discard only an interrupted append
        file.seek(SeekFrom::Start(pos))?;
        Ok(Self {
            dir: dir.into(),
            file,
            offsets,
            stored_shaders: HashSet::new(),
        })
    }

    fn append(&mut self, key: blake3::Hash, recipe: &[u8]) -> io::Result<()> {
        let len = u32::try_from(recipe.len())
            .ok()
            .filter(|n| *n > 0 && *n <= MAX_RECIPE)
            .ok_or_else(|| io::Error::other("pipeline description exceeds catalog record limit"))?;
        let at = self.file.seek(SeekFrom::End(0))?;
        let write = (|| {
            self.file.write_all(key.as_bytes())?;
            self.file.write_all(&len.to_le_bytes())?;
            self.file.write_all(recipe)
        })();
        if let Err(e) = write {
            self.file.set_len(at)?;
            return Err(e);
        }
        self.offsets.insert(key, (at + HEADER, len));
        Ok(())
    }

    fn stage_path(&self, digest: &blake3::Hash) -> PathBuf {
        let hex = digest.to_hex();
        self.dir.join("stages").join(&hex[..2]).join(&hex[2..])
    }

    fn record(&mut self, desc: &Description, shaders: &[Arc<Shader>]) -> io::Result<bool> {
        let stages: Vec<_> = shaders
            .iter()
            .map(|s| (s.stage, s.digest.to_hex().to_string()))
            .collect();
        let bytes = serde_json::to_vec(&(stages, desc.root.as_deref(), &desc.graphics))?;
        let key = blake3::hash(&bytes);
        for s in shaders {
            if self.stored_shaders.contains(&s.digest) {
                continue;
            }
            let path = self.stage_path(&s.digest);
            if !fs::metadata(&path).is_ok_and(|m| m.len() == s.container().len() as u64) {
                fs::create_dir_all(path.parent().unwrap())?;
                let temp = path.with_extension("tmp");
                fs::write(&temp, s.container())?;
                fs::rename(temp, path)?;
            }
            self.stored_shaders.insert(s.digest);
        }
        if self.offsets.contains_key(&key) {
            return Ok(false);
        }
        self.append(key, &bytes)?;
        Ok(true)
    }

    fn prepare(
        &self,
        host: &super::Host,
        cache: &mut ReplayStages,
        key: blake3::Hash,
        offset: u64,
        len: u32,
    ) -> Result<u64, String> {
        let mut bytes = vec![0; len as usize];
        self.file
            .read_exact_at(&mut bytes, offset)
            .map_err(|e| e.to_string())?;
        if blake3::hash(&bytes) != key {
            return Err("pipeline description checksum mismatch".into());
        }
        type Recipe = (Vec<(String, String)>, Option<Layout>, Option<Graphics>);
        let (refs, root, graphics): Recipe =
            serde_json::from_slice(&bytes).map_err(|e| e.to_string())?;
        let mut shaders = Vec::new();
        for (name, hash) in &refs {
            let stage = *STAGES
                .iter()
                .find(|&&s| s == name)
                .ok_or("unknown shader stage")?;
            let digest = blake3::Hash::from_hex(hash).map_err(|e| e.to_string())?;
            let bytes = cache.get(digest, || fs::read(self.stage_path(&digest)))?;
            shaders.push((stage, &hash[..16], bytes));
        }
        let stages: Vec<_> = shaders.iter().map(|s| s.0).collect();
        let description = Description {
            kind: Kind::of(&stages),
            stages,
            graphics,
            root: root.map(Arc::new),
        };
        super::pipeline::prepare_description(
            host,
            &description,
            shaders.iter().map(|(s, h, b)| (*s, *h, b.as_slice())),
        )
    }
}

pub(crate) fn note(desc: &Description, shaders: &[Arc<Shader>]) {
    static BOOK: OnceLock<Option<Mutex<Catalog>>> = OnceLock::new();
    static DISCOVER: OnceLock<bool> = OnceLock::new();
    let discover =
        *DISCOVER.get_or_init(|| std::env::var("XH_GPU_DISCOVERY").as_deref() == Ok("1"));
    let book = BOOK.get_or_init(|| {
        let dir = std::env::var_os("XH_GPU_CATALOG")?;
        match Catalog::open(Path::new(&dir)) {
            Ok(c) => {
                if discover {
                    eprintln!("capri_discovered={}", c.offsets.len());
                }
                Some(Mutex::new(c))
            }
            Err(e) => {
                eprintln!("capri_catalog_error={e}");
                None
            }
        }
    });
    if let Some(lock) = book {
        let mut c = lock.lock().unwrap_or_else(|e| e.into_inner());
        match c.record(desc, shaders) {
            Ok(true) if discover => eprintln!("capri_discovered={}", c.offsets.len()),
            Err(e) => {
                static WARN: std::sync::Once = std::sync::Once::new();
                WARN.call_once(|| eprintln!("capri_catalog_error={e}"));
            }
            _ => {}
        }
    }
}

// A complete record is the recipe digest, drawn-list key, variant fingerprint,
// and a checksum. Only successful compilations are appended. A killed worker
// can lose its last buffer, which simply queues those descriptions again.
const RECEIPT_BYTES: usize = 56;
type Receipts = HashMap<blake3::Hash, (u64, u64)>;

fn open_receipts(path: &Path, incremental: bool) -> io::Result<(Receipts, BufWriter<File>)> {
    let mut file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(!incremental)
        .open(path)?;
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes)?;
    let mut known = HashMap::new();
    for row in bytes.chunks_exact(RECEIPT_BYTES) {
        if blake3::hash(&row[..48]).as_bytes()[..8] == row[48..] {
            let key = blake3::Hash::from_bytes(row[..32].try_into().unwrap());
            known.insert(
                key,
                (
                    u64::from_le_bytes(row[32..40].try_into().unwrap()),
                    u64::from_le_bytes(row[40..48].try_into().unwrap()),
                ),
            );
        }
    }
    if bytes.len() % RECEIPT_BYTES != 0 {
        file.set_len((bytes.len() / RECEIPT_BYTES * RECEIPT_BYTES) as u64)?;
        file.seek(SeekFrom::End(0))?;
    }
    Ok((known, BufWriter::new(file)))
}

fn write_receipt(
    writer: &mut impl Write,
    recipe: blake3::Hash,
    key: u64,
    stamp: u64,
) -> io::Result<()> {
    let mut row = [0; RECEIPT_BYTES];
    row[..32].copy_from_slice(recipe.as_bytes());
    row[32..40].copy_from_slice(&key.to_le_bytes());
    row[40..48].copy_from_slice(&stamp.to_le_bytes());
    let checksum = blake3::hash(&row[..48]);
    row[48..].copy_from_slice(&checksum.as_bytes()[..8]);
    writer.write_all(&row)
}

fn pending_entries(
    catalog: &Catalog,
    known: &Receipts,
    stamp_for: impl Fn(u64) -> u64,
) -> Vec<(u64, u32, blake3::Hash)> {
    let mut pending: Vec<_> = catalog
        .offsets
        .iter()
        .filter(|(key, _)| {
            !known
                .get(*key)
                .is_some_and(|&(drawn, stamp)| stamp_for(drawn) == stamp)
        })
        .map(|(&key, &(pos, len))| (pos, len, key))
        .collect();
    pending.sort_unstable_by_key(|e| e.0);
    pending
}

fn receipt_name(host: &super::Host) -> String {
    use objc2_metal::MTLDevice;
    let mut hash = blake3::Hasher::new();
    let mut field = |value: &[u8]| {
        hash.update(&(value.len() as u64).to_le_bytes());
        hash.update(value);
    };
    field(super::shader_fingerprint().as_bytes());
    field(host.device.name().to_string().as_bytes());
    field(
        objc2_foundation::NSProcessInfo::processInfo()
            .operatingSystemVersionString()
            .to_string()
            .as_bytes(),
    );
    // Recheck after a change to the runtime or the converter binary, even at the same path.
    for path in [
        std::env::current_exe().ok(),
        std::env::var_os("XH_METALIRCONVERTER").map(PathBuf::from),
    ]
    .into_iter()
    .flatten()
    {
        if let Ok(meta) = path.metadata() {
            field(&meta.len().to_le_bytes());
            if let Ok(time) = meta.modified().and_then(|t| {
                t.duration_since(std::time::UNIX_EPOCH)
                    .map_err(io::Error::other)
            }) {
                field(&time.as_nanos().to_le_bytes());
            }
        }
    }
    let mut options: Vec<_> = std::env::vars_os()
        .filter(|(k, _)| {
            let k = k.to_string_lossy();
            k.starts_with("XH_SHADER_")
                || k.starts_with("XH_AIR_")
                || k.starts_with("XH_GPU_")
                || k.starts_with("XH_METAL")
        })
        .collect();
    options.sort();
    for (key, value) in options {
        field(key.as_encoded_bytes());
        field(value.as_encoded_bytes());
    }
    format!("prepared-v1-{}.bin", hash.finalize().to_hex())
}

/// Runs without a guest executable. False means a discovery run is needed.
pub fn prepare_discovered(incremental: bool) -> Result<bool, String> {
    let path = std::env::var_os("XH_GPU_CATALOG").ok_or("no pipeline catalog path")?;
    let catalog = Catalog::open(Path::new(&path))
        .map_err(|e| format!("cannot open pipeline catalog: {e}"))?;
    let total = catalog.offsets.len();
    if total == 0 {
        return Ok(false);
    }
    let host = super::host().ok_or_else(|| {
        eprintln!("capri_warm_processed=0 capri_warm_failed=0 capri_warm_started={total}");
        "no Metal device available to prepare pipelines"
    })?;
    let (known, writer) = open_receipts(&catalog.dir.join(receipt_name(host)), incremental)
        .map_err(|e| format!("cannot open pipeline preparation history: {e}"))?;
    let receipts = Mutex::new(Ok(writer));
    let entries = pending_entries(&catalog, &known, super::drawn::variant_stamp);
    let next = AtomicUsize::new(0);
    let reused = total - entries.len();
    eprintln!("capri_warm_reused={reused}");
    eprintln!("capri_warm_processed={reused} capri_warm_failed=0 capri_warm_started={total}");
    if entries.is_empty() {
        return Ok(true);
    }
    let progress = Mutex::new((reused, 0usize, Instant::now()));
    let threads = std::env::var("XH_GPU_WORKERS")
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
        .unwrap_or_else(|| std::thread::available_parallelism().map_or(2, |n| n.get() / 2))
        .clamp(1, 8)
        .min(entries.len());
    std::thread::scope(|scope| {
        for _ in 0..threads {
            scope.spawn(|| {
                let mut cache = ReplayStages::default();
                while let Some(&(pos, len, key)) = entries.get(next.fetch_add(1, Ordering::Relaxed)) {
                    let result = objc2::rc::autoreleasepool(|_| catalog.prepare(host, &mut cache, key, pos, len));
                    if let Ok(drawn) = result.as_ref() {
                        let mut sink = receipts.lock().unwrap_or_else(|e| e.into_inner());
                        if let Ok(writer) = sink.as_mut() {
                            if let Err(err) = write_receipt(writer, key, *drawn, super::drawn::variant_stamp(*drawn)) {
                                *sink = Err(err);
                            }
                        }
                    }
                    let mut counts = progress.lock().unwrap_or_else(|e| e.into_inner());
                    counts.0 += 1;
                    if let Err(e) = result {
                        counts.1 += 1;
                        eprintln!("capri_pipeline_failed={key} reason={e}");
                    }
                    if counts.0 == 1 || counts.0 == total || counts.2.elapsed() >= Duration::from_millis(250) {
                        eprintln!("capri_warm_processed={} capri_warm_failed={} capri_warm_started={total}", counts.0, counts.1);
                        counts.2 = Instant::now();
                    }
                }
            });
        }
    });
    super::archive::write_now();
    receipts
        .into_inner()
        .unwrap_or_else(|e| e.into_inner())
        .and_then(|mut w| w.flush())
        .map_err(|e| format!("cannot save pipeline preparation history: {e}"))?;
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn incremental_replay_queues_only_missing_failed_or_changed_recipes() {
        let dir = tempfile::tempdir().unwrap();
        let mut catalog = Catalog::open(dir.path()).unwrap();
        let path = dir.path().join("prepared");
        let keys = [b"successful".as_slice(), b"changed", b"failed", b"new"].map(blake3::hash);
        for (i, key) in keys.iter().enumerate() {
            catalog.append(*key, &[i as u8]).unwrap();
        }
        let (_, mut log) = open_receipts(&path, true).unwrap();
        write_receipt(&mut log, keys[0], 11, 1).unwrap();
        write_receipt(&mut log, keys[1], 12, 1).unwrap();
        log.write_all(&[0; 12]).unwrap(); // interrupted final record
        drop(log);
        let (known, mut log) = open_receipts(&path, true).unwrap();
        let stamp = |key| if key == 12 { 2 } else { 1 };
        let queued = |known: &Receipts| {
            pending_entries(&catalog, known, stamp)
                .into_iter()
                .map(|e| e.2)
                .collect::<Vec<_>>()
        };
        assert_eq!(queued(&known), keys[1..]);
        write_receipt(&mut log, keys[1], 12, 2).unwrap();
        write_receipt(&mut log, keys[3], 14, 1).unwrap();
        drop(log);
        let (known, _) = open_receipts(&path, true).unwrap();
        assert_eq!(queued(&known), [keys[2]]);
        let mut corrupt = fs::read(&path).unwrap();
        corrupt[0] ^= 1;
        fs::write(&path, corrupt).unwrap();
        let (known, _) = open_receipts(&path, true).unwrap();
        assert_eq!(queued(&known), [keys[0], keys[2]]);
        let (known, _) = open_receipts(&path, false).unwrap();
        assert_eq!(queued(&known), keys);
    }

    #[test]
    fn replay_reuses_verified_stages_and_retries_corrupt_reads() {
        let mut cache = ReplayStages::default();
        let digest = blake3::hash(b"common stage");
        assert!(cache.get(digest, || Ok(b"bad".to_vec())).is_err());
        let first = cache.get(digest, || Ok(b"common stage".to_vec())).unwrap();
        let reused = cache.get(digest, || panic!("stage read twice")).unwrap();
        assert!(Arc::ptr_eq(&first, &reused));
        let oversize = vec![1; 256 * 1024 + 1];
        let key = blake3::hash(&oversize);
        cache.get(key, || Ok(oversize)).unwrap();
        assert!(
            cache
                .get(key, || Err(io::Error::other("expected second read")))
                .is_err()
        );
    }

    #[test]
    fn reopens_a_catalog_with_more_than_ninety_thousand_distinct_descriptions() {
        let dir = tempfile::tempdir().unwrap();
        let mut book = Catalog::open(dir.path()).unwrap();
        for flags in 0..90_552 {
            let desc = Description {
                kind: Kind::Compute,
                stages: vec![],
                graphics: None,
                root: Some(Arc::new(Layout {
                    flags,
                    ..Layout::default()
                })),
            };
            assert!(book.record(&desc, &[]).unwrap());
        }
        drop(book);
        assert_eq!(Catalog::open(dir.path()).unwrap().offsets.len(), 90_552);
    }

    #[test]
    fn catalog_recovers_only_the_torn_tail_and_keeps_unique_records() {
        let dir = tempfile::tempdir().unwrap();
        let mut book = Catalog::open(dir.path()).unwrap();
        let desc = Description {
            kind: Kind::None,
            stages: vec![],
            root: None,
            graphics: Some(Graphics::default()),
        };
        assert!(book.record(&desc, &[]).unwrap());
        assert!(!book.record(&desc, &[]).unwrap());
        assert!(Catalog::open(dir.path()).is_err());
        let good_len = book.file.metadata().unwrap().len();
        book.file.write_all(&[1; 31]).unwrap();
        drop(book);
        let mut reopened = Catalog::open(dir.path()).unwrap();
        assert_eq!(reopened.file.metadata().unwrap().len(), good_len);
        assert!(!reopened.record(&desc, &[]).unwrap());
        let with_layout = Description {
            root: Some(Arc::new(Layout::default())),
            ..desc
        };
        assert!(reopened.record(&with_layout, &[]).unwrap());
        assert_eq!(reopened.offsets.len(), 2);
    }
}
