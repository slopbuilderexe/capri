import Foundation
import Metal

/// The game's prepared shaders: where they are kept, and whether they were prepared for
/// the runtime in use.
enum ShaderStore {
    /// Where earlier Capri builds kept them: inside the game folder.
    static func earlierURL(dumpFolder: String) -> URL {
        URL(fileURLWithPath: dumpFolder, isDirectory: true)
            .appendingPathComponent("analysis/shaders/shader-metal-cache", isDirectory: true)
    }

    /// Whether that earlier folder still holds what earlier plays made. The runtime is then
    /// told to look there too (`XH_SHADER_METAL_CACHE_ALSO`): a shader missing in Capri's
    /// own folder is taken from it instead of being compiled again, and the earlier folder
    /// is left as it is.
    static func earlierHoldsFiles(dumpFolder: String) -> Bool {
        CapriData.holdsFiles(earlierURL(dumpFolder: dumpFolder))
    }

    /// What a warm-up pass leaves in the shader folder when it has run.
    struct Marker: Codable {
        var preparedAt: Date
        var seconds: Int
        var pipelines: Int
        /// The runtime the pass ran with: shaders are prepared per runtime build.
        var runtime: String
        var finished: Bool
        var fullWarmup: Bool?
        var catalogBytes: Int?
        /// How many times the game was started for it (absent in markers of earlier builds).
        var passes: Int?
        /// Passes the game ended by itself, and what the last such ending was.
        var restarts: Int?
        var lastEnding: String?
    }

    /// The list of materials drawn with (`XH_GPU_DRAWN_LIST`), beside the prepared shaders.
    static var drawnListURL: URL { CapriData.shaderCacheURL.appendingPathComponent("drawn-pipelines.list") }

    /// How many entries that list holds (one a line).
    static func drawnListEntries() -> Int {
        guard let data = try? Data(contentsOf: drawnListURL) else { return 0 }
        return data.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
    }

    /// The warm-up's state in a few lines, for a run dump.
    static func summaryLines(binaryPath: String?) -> [String] {
        var lines: [String] = []
        if let m = marker() {
            let sameRuntime = binaryPath.map { m.runtime == runtimeIdentity(binaryPath: $0) }
            lines.append("- Warm-up: **\(m.finished ? "finished" : "not finished")**, \(ISO8601DateFormatter().string(from: m.preparedAt)), \(m.seconds) s, \(m.pipelines) pipelines")
            lines.append("- Game starts: \(m.passes.map(String.init) ?? "n/a") (ended by itself: \(m.restarts.map(String.init) ?? "n/a"))")
            if let ending = m.lastEnding, !ending.isEmpty { lines.append("- Last early ending: \(ending)") }
            lines.append("- For the runtime in use: \(sameRuntime.map { $0 ? "yes" : "NO (another build)" } ?? "unknown")")
        } else {
            lines.append("- Warm-up: **never run** in this data folder")
        }
        lines.append("- Materials remembered from earlier runs: \(drawnListEntries())")
        return lines
    }

    private static var markerURL: URL { CapriData.shaderCacheURL.appendingPathComponent("capri-warmup.json") }

    static func marker(in catalog: URL? = nil) -> Marker? {
        let markerURL = catalog?.appendingPathComponent("prepared.json") ?? Self.markerURL
        guard let data = try? Data(contentsOf: markerURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Marker.self, from: data)
    }

    static func write(_ marker: Marker, in catalog: URL) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(marker) {
            try? data.write(to: catalog.appendingPathComponent("prepared.json"), options: .atomic)
            try? data.write(to: markerURL, options: .atomic)
        }
    }

    private static let identityLock = NSLock()
    private static var identityCache: [String: String] = [:]

    /// What tells one shader-translator build from another: `xhost --shader-fingerprint`
    /// (content hash of `victory-shader`), cached in memory by binary path + size + date.
    /// Launcher or runtime updates that do not change the shader translator keep the same
    /// identity so already-cached shaders are never unnecessarily invalidated.
    /// Falls back to binary size + date for older `xhost` binaries.
    static func runtimeIdentity(binaryPath: String) -> String {
        let attributes = try? FileManager.default.attributesOfItem(atPath: binaryPath)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        let date = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let cacheKey = "\(binaryPath)|\(size)-\(Int(date))"

        identityLock.lock()
        if let cached = identityCache[cacheKey] {
            identityLock.unlock()
            return cached
        }
        identityLock.unlock()

        var resolved = "\(size)-\(Int(date))"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binaryPath)
        proc.arguments = ["--shader-fingerprint"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        if (try? proc.run()) != nil {
            proc.waitUntilExit()
            if proc.terminationStatus == 0 {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                if let out = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   out.hasPrefix("sf1-"), out.count >= 12 {
                    resolved = out
                }
            }
        }

        identityLock.lock()
        identityCache[cacheKey] = resolved
        identityLock.unlock()
        return resolved
    }

    enum State: Equatable {
        /// Never prepared in this data folder.
        case notPrepared
        /// Prepared, but for another runtime build (an updated Capri).
        case otherRuntime
        case prepared(Date)
        /// A pass that was stopped, or ended early: what it made is kept.
        case partly(Date)

        var isPrepared: Bool {
            switch self {
            case .prepared: return true
            case .partly, .notPrepared, .otherRuntime: return false
            }
        }
    }

    static func state(binaryPath: String?, catalog: URL?) -> State {
        guard let catalog, let marker = marker(in: catalog) else { return .notPrepared }
        if let binaryPath, marker.runtime != runtimeIdentity(binaryPath: binaryPath) { return .otherRuntime }
        let size = try? catalog.appendingPathComponent("recipes-v1.bin").resourceValues(forKeys: [.fileSizeKey]).fileSize
        return marker.catalogBytes != nil && marker.catalogBytes == size && marker.finished && marker.fullWarmup == true ? .prepared(marker.preparedAt) : .partly(marker.preparedAt)
    }
}

/// Discover the first batch in an isolated guest run, then replay all saved
/// descriptions in a Metal process before gameplay. Normal play records additional descriptions.
enum ShaderWarmupService {
    enum Stage: Equatable {
        case checking
        case discovering
        case warming
        case finishing
    }

    struct Progress: Equatable {
        var stage: Stage
        /// 0...1 over the whole task.
        var fraction: Double
        var detail: String
        var elapsed: Int = 0
        var remainingSeconds: Int?
        var pipelines: Int = 0
        /// Which start of the game this is (from 1), and why the one before ended.
        var pass: Int = 1
        var note: String = ""
        /// The game's latest lines, as a terminal would show them.
        var logLines: [String] = []
    }

    enum Outcome {
        case finished(seconds: Int, pipelines: Int, failures: Int, runtime: String)
        case stopped(seconds: Int, pipelines: Int)
        /// The game ended by itself before the time was up, in every start made.
        case endedEarly(seconds: Int, pipelines: Int, passes: Int, lastLine: String)
        case failed(String)
    }

    /// How long the pass runs unless stopped: the start-up, the menus and the opening
    /// scenes of a new game.
    static let defaultSeconds = 420

    /// Retry an empty discovery once. Any saved records go straight to offline replay.
    static let maxPasses = 2

    /// Enter every five seconds through the start-up screens and the menu into a new game;
    /// after that the opening plays by itself (as the test runs' own script does).
    static let keys = stride(from: 15, through: 75, by: 5).map { "\($0):Enter" }.joined(separator: ",")

    /// A game already running on this Mac (two at once do not fit in memory).
    static func gameIsRunning() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-x", "xhost"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// An empty catalog exits with 3 before xhost initializes Metal or loads a game.
    static func reportingRuntime(selected: String, bundled: String?) throws -> String? {
        let fm = FileManager.default
        var visited = Set<URL>()
        for path in [selected, bundled].compactMap({ $0 }) {
            let binary = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
            guard visited.insert(binary).inserted, fm.isExecutableFile(atPath: binary.path) else { continue }
            let scratch = fm.temporaryDirectory.appendingPathComponent("capri-runtime-probe-" + UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: scratch) }

            let probe = Process()
            probe.executableURL = binary
            probe.arguments = ["--prepare-incremental"]
            probe.currentDirectoryURL = scratch
            probe.environment = ProcessInfo.processInfo.environment.merging([
                "XH_GPU_CATALOG": scratch.path, "XH_STATE_DIR": scratch.path, "XH_SHADER_METAL_CACHE": scratch.path
            ]) { _, temporary in temporary }
            probe.standardInput = FileHandle.nullDevice
            probe.standardOutput = FileHandle.nullDevice
            probe.standardError = FileHandle.nullDevice
            let exited = DispatchSemaphore(value: 0)
            probe.terminationHandler = { _ in exited.signal() }
            do { try probe.run() } catch { continue }
            if exited.wait(timeout: .now() + 5) == .timedOut {
                if probe.isRunning { end(probe) }
                continue
            }
            if probe.terminationReason == .exit && probe.terminationStatus == 3 &&
                fm.fileExists(atPath: scratch.appendingPathComponent("recipes-v1.bin").path) { return path }
        }
        return nil
    }

    static func run(
        config: LauncherConfig,
        report: RomValidationReport?,
        fullReplay: Bool = false,
        seconds cap: Int = defaultSeconds,
        isCancelled: @escaping () -> Bool,
        progress: @escaping (Progress) -> Void
    ) -> Outcome {
        progress(Progress(stage: .checking, fraction: 0, detail: "Checking the game and the runtime…"))
        guard let dump = config.dumpFolderPath, !dump.isEmpty else {
            return .failed(LaunchError.invalidDumpFolder.localizedDescription)
        }
        guard MTLCreateSystemDefaultDevice() != nil else {
            return .failed("macOS did not provide a Metal device. Pipeline preparation requires a Metal GPU.")
        }
        if gameIsRunning() {
            return .failed("The game is running. Close it first: two at once do not fit in memory.")
        }

        var quiet = config
        quiet.recordNextRun = false
        quiet.renderMode = .lit
        let selected = GameLauncherService.runtimePath(config: quiet, report: report, rootURL: URL(fileURLWithPath: dump))
        let runtime: String
        do {
            guard let supported = try reportingRuntime(selected: selected, bundled: BundledRuntime.inspect().xhostPath) else {
                return .failed("Neither the selected xhost nor the bundled xhost completed the empty pipeline catalog check.")
            }
            runtime = supported
        } catch {
            return .failed("Capri could not create its temporary runtime check. " + error.localizedDescription)
        }
        quiet.xhostBinaryPath = runtime
        let plan: LaunchPlan
        do {
            plan = try GameLauncherService.buildPlan(config: quiet, report: report, runNameOverride: "warmup")
        } catch {
            return .failed(error.localizedDescription)
        }
        return prepare(plan: plan, dump: dump, work: CapriData.warmupURL, seconds: cap, fullReplay: fullReplay,
                       isCancelled: isCancelled, progress: progress)
    }

    static func prepare(plan: LaunchPlan, dump: String, work: URL, seconds cap: Int, fullReplay: Bool = false,
                        isCancelled: () -> Bool, progress: (Progress) -> Void) -> Outcome {
        let fm = FileManager.default
        let lockFD = open(work.appendingPathComponent("prepare.lock").path, O_CREAT | O_RDWR, 0o600)
        guard lockFD >= 0 else { return .failed("Could not open the shader preparation lock.") }
        defer { close(lockFD) }
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { return .failed("Another shader preparation is running.") }
        guard let folder = plan.environment["XH_GPU_CATALOG"] else { return .failed("Missing title pipeline catalog.") }
        let catalog = URL(fileURLWithPath: folder)
        let recipes = catalog.appendingPathComponent("recipes-v1.bin")
        let began = Date()
        let state = work.appendingPathComponent("state", isDirectory: true)
        var env = ProcessInfo.processInfo.environment.merging(plan.environment) { _, planned in planned }
        env["XH_SHADER_METAL_CACHE"] = CapriData.shaderCacheURL.path
        env["XH_GPU_DISCOVERY"] = "0"
        env["XH_GPU_FULL_WARMUP"] = "0"
        env["XH_GPU_WIREFRAME"] = "0"
        env["XH_GPU_FRAMEGEN"] = "off"
        env["XH_GPU_DRAWN_LIST"] = ShaderStore.drawnListURL.path
        env["XH_GPU_DRAWN_PREBUILD_MAX"] = String(UInt64.max)
        env["XH_WINDOW"] = "0"
        env["XH_AUDIO"] = "0"
        for key in ["XH_GPU_SCREENSHOT", "XH_GPU_SCREENSHOT_PAIR", "XH_DUMP_THREADS", "XH_GPU_TIMES"] {
            env.removeValue(forKey: key)
        }
        var starts = 0
        var succeeded = 0
        func elapsed() -> Int { Int(Date().timeIntervalSince(began)) }
        func stopped() -> Outcome { .stopped(seconds: elapsed(), pipelines: succeeded) }

        func replayCatalog() throws -> Outcome? {
            if isCancelled() { return stopped() }
            progress(Progress(stage: .checking, fraction: 0, detail: "Reading discovered pipelines…"))
            let log = work.appendingPathComponent("warmup.log")
            var final: (processed: Int, failed: Int, started: Int)?
            var baseline: (time: TimeInterval, processed: Int)?
            var lastGrowth = ProcessInfo.processInfo.systemUptime
            var reused = 0
            let command = fullReplay ? "--prepare-discovered" : "--prepare-incremental"
            let status = try runChild(plan, args: [command], env: env, logURL: log) { lines, tail in
                let now = ProcessInfo.processInfo.systemUptime
                for line in lines where line.hasPrefix("capri_catalog_error=") {
                    throw WarmError(String(line.dropFirst("capri_catalog_error=".count)))
                }
                if let row = lines.last(where: { $0.hasPrefix("capri_warm_reused=") }),
                   let value = Int(row.dropFirst("capri_warm_reused=".count)), value >= 0 { reused = value }
                if let count = warmCounts(in: lines.joined(separator: "\n")) {
                    if baseline == nil { baseline = (now, count.processed) }
                    if final?.processed != count.processed { lastGrowth = now }
                    final = count
                }
                if let count = final {
                    succeeded = count.processed - count.failed
                    var remaining: Int?
                    if let baseline, now - lastGrowth < 10, now - baseline.time >= 5,
                       count.processed - baseline.processed >= 2, count.started > count.processed {
                        let estimate = Double(count.started - count.processed) * (now - baseline.time)
                            / Double(count.processed - baseline.processed)
                        remaining = Int(exactly: estimate.rounded(.up))
                    }
                    let queued = count.started - min(reused, count.started)
                    let processed = max(0, count.processed - reused)
                    progress(Progress(stage: queued == 0 ? .finishing : .warming, fraction: queued == 0 ? 1 : Double(processed) / Double(queued),
                        detail: queued == 0 ? "All \(reused) pipelines are already prepared." :
                            "\(reused) already prepared · \(processed) of \(queued) checked this run · \(count.failed) failed",
                        elapsed: elapsed(), remainingSeconds: remaining, pipelines: succeeded, pass: 1, logLines: terminalLines(tail)))
                }
                if isCancelled() { return true }
                if now - lastGrowth >= Double(cap) { throw WarmError("Preparation stopped reporting progress. See warmup.log.") }
                return false
            }
            if isCancelled() { return stopped() }
            // xhost checks the records under its catalog lock and returns 3 only when empty.
            if status == 3 && final == nil { return nil }
            guard status == 0, let count = final, count.started > 0, count.processed == count.started else {
                return .failed("Preparation ended before the entire catalog was processed (exit \(status)). See warmup.log.")
            }
            // Earlier launchers left this marker after interrupted discovery.
            try? fm.removeItem(at: catalog.appendingPathComponent("discovery-in-progress"))
            ShaderStore.write(ShaderStore.Marker(preparedAt: Date(), seconds: elapsed(), pipelines: succeeded,
                runtime: ShaderStore.runtimeIdentity(binaryPath: plan.binaryPath), finished: count.failed == 0, fullWarmup: true,
                catalogBytes: try? recipes.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                passes: starts, restarts: max(0, starts - 1), lastEnding: "\(count.started) discovered, \(count.failed) failed"), in: catalog)
            return .finished(seconds: elapsed(), pipelines: succeeded, failures: count.failed, runtime: plan.binaryPath)
        }

        do {
            try fm.createDirectory(at: catalog, withIntermediateDirectories: true)
            if let result = try replayCatalog() { return result }
            try? fm.removeItem(at: state)
            let localSeed = URL(fileURLWithPath: dump).appendingPathComponent("analysis/host/draw_run/state_backup/state_after_y2").path
            if let seed = [BundledRuntime.inspect().seedStateDir, localSeed].compactMap({ $0 }).first(where: { fm.fileExists(atPath: $0) }) {
                try fm.copyItem(atPath: seed, toPath: state.path)
            } else {
                try fm.createDirectory(at: state, withIntermediateDirectories: true)
            }
            defer { try? fm.removeItem(at: state) }
            var discoveryEnv = env
            // The shipping FSR tables used during the opening require a 1080p Quality context.
            // Offline replay and normal gameplay retain their own settings.
            discoveryEnv["XH_TITLE_OUTPUT"] = "1920x1080"
            discoveryEnv["XH_TITLE_RENDER_SCALE"] = String(2.0 / 3.0)
            discoveryEnv["XH_GPU_UPSCALER"] = "metalfx"
            discoveryEnv["XH_GPU_DISCOVERY"] = "1"
            discoveryEnv["XH_STATE_DIR"] = state.path
            discoveryEnv["XH_KEYS"] = keys
            discoveryEnv["XH_CONTROLLER"] = "0"
            var lastEnding = ""
            while starts < maxPasses {
                if isCancelled() { return stopped() }
                starts += 1
                let start = Date()
                var lastGrowth = start
                var count = 0
                var timedOut = false
                let log = work.appendingPathComponent("discovery-\(starts).log")
                let status = try runChild(plan, args: [plan.exePath], env: discoveryEnv, logURL: log) { lines, tail in
                    for line in lines {
                        if line.hasPrefix("capri_catalog_error=") { throw WarmError(String(line.dropFirst("capri_catalog_error=".count))) }
                        if line.hasPrefix("capri_discovered="), let value = Int(line.dropFirst("capri_discovered=".count)) {
                            if value > count { lastGrowth = Date(); count = value }
                        }
                    }
                    progress(Progress(stage: .discovering, fraction: 0, detail: "\(count) distinct pipelines discovered", elapsed: elapsed(), pass: starts, logLines: terminalLines(tail)))
                    if isCancelled() { return true }
                    let idle = Date().timeIntervalSince(lastGrowth)
                    timedOut = idle >= Double(cap)
                    return timedOut || (count > 0 && Date().timeIntervalSince(start) >= 120 && idle >= 45)
                }
                if isCancelled() { return stopped() }
                lastEnding = "Discovery process exited (\(status)). See \(log.lastPathComponent)."
                if let result = try replayCatalog() { return result }
                if timedOut { throw WarmError("Discovery saved no pipelines for \(cap) seconds. See \(log.lastPathComponent).") }
            }
            return .endedEarly(seconds: elapsed(), pipelines: 0, passes: starts, lastLine: "No replayable descriptions were saved. \(lastEnding)")
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private struct WarmError: LocalizedError {
        var errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    /// Consume complete records, including the final bytes from a short-lived child.
    private static func runChild(_ plan: LaunchPlan, args: [String], env: [String: String], logURL: URL,
                                 update: ([Substring], String) throws -> Bool) throws -> Int32 {
        try Data().write(to: logURL)
        let writer = try FileHandle(forWritingTo: logURL)
        defer { try? writer.close() }
        let reader = try FileHandle(forReadingFrom: logURL)
        defer { try? reader.close() }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: plan.binaryPath)
        child.arguments = args
        child.currentDirectoryURL = URL(fileURLWithPath: plan.workingDirectory)
        child.environment = env
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = writer
        child.standardError = writer
        try child.run()
        setRunning(child.processIdentifier)
        defer {
            if child.isRunning { end(child) }
            child.waitUntilExit()
            setRunning(0)
        }
        var remainder = Data()
        while true {
            let active = child.isRunning
            var records = [Substring]()
            while let chunk = try reader.read(upToCount: 128 * 1024), !chunk.isEmpty {
                remainder.append(chunk)
                guard let newline = remainder.lastIndex(of: 10) else { continue }
                let lines = String(decoding: remainder[...newline], as: UTF8.self).split(separator: "\n")
                records.append(contentsOf: lines.filter { $0.hasPrefix("capri_") })
                remainder.removeSubrange(...newline)
            }
            if try update(records, cleaned(tail(logURL: logURL))) {
                if child.isRunning { end(child) }
                break
            }
            if !active { break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        child.waitUntilExit()
        return child.terminationStatus
    }

    /// A log line as the card shows it: no date, no home folder, not longer than the card.
    static func shortened(_ line: String, to limit: Int = 150) -> String {
        var s = line.replacingOccurrences(of: "^[0-9T:.\\-]+Z\\s+", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        s = s.replacingOccurrences(of: "victory_[a-z_]+::", with: "", options: .regularExpression)
        return s.count > limit ? String(s.prefix(limit - 1)) + "…" : s
    }

    /// The game's latest lines for the card.
    static func terminalLines(_ text: String, count: Int = 9) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: true).suffix(count).map { shortened(String($0)) }
    }

    /// (The log's colour codes are not for the user, and stand between a counter's name
    /// and its value.)
    static func cleaned(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
    }

    private static let runningLock = NSLock()
    private static var runningPID: pid_t = 0

    private static func setRunning(_ pid: pid_t) {
        runningLock.lock(); runningPID = pid; runningLock.unlock()
    }

    /// Ends a pass that is running, at once (Capri is quitting).
    static func endRunningPass() {
        runningLock.lock(); let pid = runningPID; runningLock.unlock()
        if pid > 0 { kill(pid, SIGKILL) }
    }

    /// Ends the game: asked first, then made to.
    private static func end(_ process: Process) {
        process.terminate()
        let deadline = Date().addingTimeInterval(3)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
    }

    private static func tail(logURL: URL, bytes: UInt64 = 96 * 1024) -> String {
        guard let handle = try? FileHandle(forReadingFrom: logURL) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > bytes ? size - bytes : 0)
        let data = (try? handle.readToEnd()) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    static func warmCounts(in text: String) -> (processed: Int, failed: Int, started: Int)? {
        for line in text.split(separator: "\n").reversed() where line.hasPrefix("capri_warm_processed=") {
            let fields = line.split(separator: " ")
            guard fields.count == 3, fields[1].hasPrefix("capri_warm_failed="), fields[2].hasPrefix("capri_warm_started="),
                  let total = Int(fields[0].dropFirst("capri_warm_processed=".count)),
                  let failed = Int(fields[1].dropFirst("capri_warm_failed=".count)),
                  let started = Int(fields[2].dropFirst("capri_warm_started=".count)),
                  started >= total, total >= failed, failed >= 0 else { continue }
            return (total, failed, started)
        }
        return nil
    }

}
