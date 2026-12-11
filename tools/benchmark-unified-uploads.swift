// Usage: swift tools/benchmark-unified-uploads.swift
import Foundation
import Metal

struct BenchError: LocalizedError {
    var errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

func run() throws {
    guard let gpu = MTLCreateSystemDefaultDevice(), gpu.hasUnifiedMemory,
          let queue = gpu.makeCommandQueue() else {
        throw BenchError("An accessible unified-memory Metal GPU is required.")
    }

    let width = 512, height = 512, slices = 6
    let row = width * 4, bytes = row * height
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
        width: width, height: height, mipmapped: false)
    descriptor.textureType = .type2DArray
    descriptor.arrayLength = slices
    descriptor.storageMode = .private
    guard let texture = gpu.makeTexture(descriptor: descriptor),
          let readback = gpu.makeBuffer(length: bytes * slices, options: .storageModeShared) else {
        throw BenchError("Could not allocate benchmark textures or buffers.")
    }
    func encoder() throws -> (MTLCommandBuffer, MTLBlitCommandEncoder) {
        guard let command = queue.makeCommandBuffer(), let blit = command.makeBlitCommandEncoder() else {
            throw BenchError("Could not start a Metal transfer.")
        }
        return (command, blit)
    }
    func completed(_ command: MTLCommandBuffer) throws {
        command.waitUntilCompleted()
        guard command.status == .completed else { throw command.error ?? BenchError("Metal transfer failed.") }
    }

    func sample(batched: Bool, seed: Int) throws -> Double {
        let size = MTLSize(width: width, height: height, depth: 1)
        var pending = [MTLCommandBuffer]()
        let start = DispatchTime.now().uptimeNanoseconds
        for first in stride(from: 0, to: slices, by: batched ? slices : 1) {
            let count = batched ? slices : 1
            let buffer: MTLBuffer
            if batched {
                guard let shared = gpu.makeBuffer(length: bytes * count, options: .storageModeShared) else {
                    throw BenchError("Shared allocation failed.")
                }
                for i in 0..<count { memset(shared.contents().advanced(by: i * bytes), Int32(seed + first + i), bytes) }
                buffer = shared
            } else {
                let linear = [UInt8](repeating: UInt8(seed + first), count: bytes)
                guard let copied = linear.withUnsafeBytes({ gpu.makeBuffer(bytes: $0.baseAddress!, length: bytes, options: .storageModeShared) }) else {
                    throw BenchError("Copied allocation failed.")
                }
                buffer = copied
            }
            let (command, blit) = try encoder()
            for i in 0..<count {
                blit.copy(from: buffer, sourceOffset: i * bytes, sourceBytesPerRow: row,
                    sourceBytesPerImage: bytes, sourceSize: size, to: texture,
                    destinationSlice: first+i, destinationLevel: 0, destinationOrigin: MTLOrigin())
            }
            blit.endEncoding()
            command.commit()
            pending.append(command)
        }
        for command in pending { try completed(command) }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6

        // Verify every slice after the timed interval with different data on each run.
        let (command, blit) = try encoder()
        for i in 0..<slices {
            blit.copy(from: texture, sourceSlice: i, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                sourceSize: size, to: readback, destinationOffset: i * bytes,
                destinationBytesPerRow: row, destinationBytesPerImage: bytes)
        }
        blit.endEncoding()
        command.commit()
        try completed(command)
        for i in 0..<slices {
            let data = UnsafeRawBufferPointer(start: readback.contents().advanced(by: i * bytes), count: bytes)
            guard data.allSatisfy({ $0 == UInt8(seed + i) }) else { throw BenchError("Readback mismatch in slice \(i).") }
        }
        return elapsed
    }

    var times = [[Double](), [Double]()]
    for round in 0..<8 {
        for mode in (round.isMultiple(of: 2) ? [0, 1] : [1, 0]) {
            let ms = try autoreleasepool { try sample(batched: mode == 1, seed: round * 16 + mode * 8) }
            if round > 0 { times[mode].append(ms) }
        }
    }
    print("\(gpu.name) · 6 MiB per upload · seven timed runs per mode")
    for (index, label) in ["Separate copies", "Shared batch"].enumerated() {
        let ms = times[index].sorted()[3]
        print(String(format: "%@: %.3f ms median (%.2f GiB/s)", label, ms, 6 / 1024.0 / (ms / 1000)))
    }
}
do { try run() } catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
}
