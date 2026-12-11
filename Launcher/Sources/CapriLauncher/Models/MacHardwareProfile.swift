import Foundation
import IOKit
import Darwin

/// Inputs to the launch recommendation. Keep detection separate from the policy so
/// other Mac configurations can be exercised without changing the running machine.
struct MacHardwareProfile {
    let product: String
    let chip: String
    let gpuCores: Int?
    let memoryGB: Int
    let cpuCores: Int

    static let current: MacHardwareProfile = {
        let productNode = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        let accelerator = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"))
        defer {
            if productNode != 0 { IOObjectRelease(productNode) }
            if accelerator != 0 { IOObjectRelease(accelerator) }
        }
        func property(_ node: io_registry_entry_t, _ key: String) -> Any? {
            guard node != 0 else { return nil }
            return IORegistryEntryCreateCFProperty(node, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }
        func name(_ key: String) -> String? {
            let value = property(productNode, key)
            if let data = value as? Data {
                return String(bytes: data.prefix { $0 != 0 }, encoding: .utf8)
            }
            return value as? String
        }
        var cpuBrand = [CChar](repeating: 0, count: 128)
        var count = cpuBrand.count
        let chip = name("product-soc-name") ?? (sysctlbyname("machdep.cpu.brand_string", &cpuBrand, &count, nil, 0) == 0 ? String(cString: cpuBrand) : "")
        let system = ProcessInfo.processInfo
        return Self(product: name("product-name") ?? "", chip: chip,
                    gpuCores: (property(accelerator, "gpu-core-count") as? NSNumber)?.intValue,
                    memoryGB: Int(system.physicalMemory >> 30), cpuCores: system.activeProcessorCount)
    }()

    var preset: LauncherPreset {
        let families = ["MacBook Air", "MacBook Pro", "MacBook Neo", "Mac mini", "Mac Studio", "Mac Pro", "iMac"]
        let family = families.first { product.localizedCaseInsensitiveContains($0) }
        let chipName = chip.replacingOccurrences(of: "Apple ", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        let chipWords = chipName.uppercased().split(separator: " ")
        let series = chipWords.first ?? ""
        let generation = series.first == "M" ? Int(series.dropFirst()) ?? 0 : 0
        let compact = family == "MacBook Air" || family == "MacBook Neo" || family == nil
        let ram = max(1, memoryGB)
        let fallbackCores: Int
        switch chipWords.last {
        case "ULTRA": fallbackCores = 48
        case "MAX": fallbackCores = 24
        case "PRO" where generation > 0: fallbackCores = 14
        default: fallbackCores = 7
        }
        let cores = max(1, gpuCores ?? fallbackCores)

        // Starting budgets for real frames. GPU width and cooling determine render
        // scale; RAM separately limits the texture set and the amount pinned by the host.
        // Express each step as an existing runtime render scale. Two adjacent
        // chip generations can share a setting when RAM or GPU width is limiting.
        let scales = ["0.3334", "0.36", "0.4001", "0.42", "0.4448", "0.48", "0.5001",
                      "0.55", "0.60", "0.6667", "0.70"]
        let widthTier: Int
        switch cores {
        case ..<8: widthTier = 0
        case 8...10: widthTier = 1
        case 11...19: widthTier = 2
        case 20...31: widthTier = 3
        case 32...47: widthTier = 4
        default: widthTier = 5
        }
        let generationHeadroom = min(5, max(0, generation - 1))
        let coolingHeadroom = compact ? 0 : 2
        let scaleIndex = min(scales.count - 1, max(0, max(0, widthTier * 2 - 1) + generationHeadroom
                                                   + coolingHeadroom - (ram < 16 ? 2 : 0)))
        let texture = ram < 12 ? 128 : ram < 24 || cores < 12 ? 256 : ram < 48 || cores < 24 ? 512 : 1024
        let workers = max(1, min(cpuCores / 2, compact ? 4 : ram < 24 ? 6 : 10))
        let values = [
            "XH_TITLE_RENDER_SCALE": scales[scaleIndex],
            "XH_GPU_FRAMEGEN": "off",
            "XH_GPU_UPSCALER": "metalfx",
            "XH_GPU_RT": "metal",
            "XH_GPU_WORKERS": String(workers),
            "XH_GPU_TEXTURE_MAX": String(texture),
            "XH_GPU_HEAP_TEXTURE_MB": String(min(6144, max(512, ram * 96 / 128 * 128))),
            "XH_MEM_PIN_MAX_MB": String(min(16000, max(1000, ram * 300 / 250 * 250))),
            "XH_GPU_CARD_BUDGET_MB": ram <= 24 ? String(max(1024, ram * 448 / 256 * 256)) : "0"
        ]
        let model = family ?? "Mac"
        let label = [model, chipName, "\(ram) GB"].filter { !$0.isEmpty }.joined(separator: " · ")
        let percent = Int((DisplayInfo.renderScale(scales[scaleIndex]) * 100).rounded())
        return LauncherPreset(id: "this-mac", name: label,
                              subtitle: "Native frame rate · \(percent)% render scale · \(texture)px textures · \(workers) shader workers",
                              icon: model.hasPrefix("MacBook") ? "laptopcomputer" : "desktopcomputer",
                              renderMode: .lit, overrides: values)
    }
}
