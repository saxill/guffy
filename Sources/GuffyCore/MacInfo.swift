import Foundation
#if canImport(Metal)
import Metal
#endif
#if canImport(IOKit)
import IOKit
#endif

/// What this computer has to offer a model.
public struct MacInfo: Codable, Sendable, Equatable {
    public var chip: String
    public var appleSilicon: Bool
    /// All the memory, in bytes.
    public var memory: UInt64
    /// What isn't in use right now.
    public var free: UInt64
    /// How much of the memory macOS lets the graphics part of the chip use. Apple Silicon only.
    public var graphics: UInt64?
    /// Gigabytes the memory can move in a second. Unknown for new chips.
    public var bandwidth: Double?
    /// True when `bandwidth` was timed on this computer rather than taken from Apple's specifications.
    public var bandwidthTimed: Bool

    public init(chip: String, appleSilicon: Bool, memory: UInt64, free: UInt64, graphics: UInt64?,
                bandwidth: Double?, bandwidthTimed: Bool = false) {
        self.chip = chip
        self.appleSilicon = appleSilicon
        self.memory = memory
        self.free = free
        self.graphics = graphics
        self.bandwidth = bandwidth
        self.bandwidthTimed = bandwidthTimed
    }

    /// The most a model can take: the graphics share on Apple Silicon, the memory less what macOS needs on Intel.
    public var comfortable: UInt64 { min(graphics ?? .max, afterSystem) }
    /// What is left when macOS has what it needs.
    public var afterSystem: UInt64 {
        let gib: UInt64 = 1 << 30
        let system = min(max(memory / 100 * 15, 2 * gib), 6 * gib)
        return memory > system ? memory - system : 0
    }

    /// Memory bandwidth from Apple's specifications, in GB/s.
    static func bandwidth(chip: String, graphicsCores: Int?) -> Double? {
        let cores = graphicsCores ?? 0
        switch chip.replacingOccurrences(of: "Apple ", with: "") {
        case "M1": return 68
        case "M1 Pro": return 200
        case "M1 Max": return 400
        case "M1 Ultra": return 800
        case "M2": return 100
        case "M2 Pro": return 200
        case "M2 Max": return 400
        case "M2 Ultra": return 800
        case "M3": return 100
        case "M3 Pro": return 150
        case "M3 Max": return cores >= 40 ? 400 : 300
        case "M3 Ultra": return 800
        case "M4": return 120
        case "M4 Pro": return 273
        case "M4 Max": return cores >= 40 ? 546 : 410
        case "M5": return 154
        case "M5 Pro": return 307
        case "M5 Max": return cores >= 40 ? 614 : 460
        case "M5 Ultra": return 1228
        case "M6": return 154
        default: return nil
        }
    }

    /// Reads this computer. Off Apple Silicon it times the memory, which takes about a fifth of a second.
    public static func current() -> MacInfo {
        #if os(macOS)
        let chip = sysctlText("machdep.cpu.brand_string") ?? "Unknown chip"
        let silicon = sysctlNumber("hw.optional.arm64") == 1
        let memory = sysctlNumber("hw.memsize") ?? ProcessInfo.processInfo.physicalMemory
        var graphics: UInt64?
        if silicon {
            if let limit = sysctlNumber("iogpu.wired_limit_mb"), limit > 0, limit < 1 << 30 {
                graphics = limit << 20
            } else {
                #if canImport(Metal)
                graphics = MTLCreateSystemDefaultDevice()?.recommendedMaxWorkingSetSize
                #endif
            }
        }
        let known = silicon ? bandwidth(chip: chip, graphicsCores: graphicsCores()) : nil
        return MacInfo(chip: tidy(chip), appleSilicon: silicon, memory: memory, free: freeNow(of: memory),
                       graphics: graphics, bandwidth: known ?? (silicon ? nil : MemoryTimer.read()), bandwidthTimed: !silicon)
        #else
        // Linux, for tests and for the terminal commands.
        if ProcessInfo.processInfo.environment["GUFFY_PRETEND"] == "m2pro" {
            return MacInfo(chip: "Apple M2 Pro", appleSilicon: true, memory: 32 << 30, free: 19 << 30,
                           graphics: 22_906_503_168, bandwidth: 200)
        }
        let info = (try? String(contentsOfFile: "/proc/meminfo", encoding: .utf8)) ?? ""
        let free = info.split(separator: "\n").first { $0.hasPrefix("MemAvailable:") }?
            .split(separator: " ").dropFirst().first.flatMap { UInt64($0) } ?? 0
        let cpu = ((try? String(contentsOfFile: "/proc/cpuinfo", encoding: .utf8)) ?? "").split(separator: "\n")
            .first { $0.hasPrefix("model name") }?.split(separator: ":").last.map(String.init) ?? "Unknown chip"
        return MacInfo(chip: tidy(cpu), appleSilicon: false, memory: ProcessInfo.processInfo.physicalMemory,
                       free: free * 1024, graphics: nil, bandwidth: MemoryTimer.read(), bandwidthTimed: true)
        #endif
    }

    /// "Intel(R) Core(TM) i7-9750H CPU @ 2.60GHz" to "Intel Core i7-9750H".
    static func tidy(_ chip: String) -> String {
        var name = chip.replacingOccurrences(of: "(R)", with: "").replacingOccurrences(of: "(TM)", with: "")
        if let at = name.range(of: "@") { name = String(name[..<at.lowerBound]) }
        name = name.replacingOccurrences(of: " CPU", with: " ")
        return name.split(separator: " ").joined(separator: " ")
    }

    #if os(macOS)
    private static func sysctlText(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: size + 1)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }

    private static func sysctlNumber(_ name: String) -> UInt64? {
        var value: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        // Some of these are 4 bytes long. Macs store the low bytes first, so both sizes read right.
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return value
    }

    /// The same sum Activity Monitor shows as "Memory Used", taken from the whole.
    private static func freeNow(of memory: UInt64) -> UInt64 {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        let apps = UInt64(stats.internal_page_count) - min(UInt64(stats.purgeable_count), UInt64(stats.internal_page_count))
        let used = (apps + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)) * UInt64(getpagesize())
        return memory > used ? memory - used : 0
    }

    private static func graphicsCores() -> Int? {
        #if canImport(IOKit)
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, "gpu-core-count" as CFString, kCFAllocatorDefault, 0)
        return (value?.takeRetainedValue() as? NSNumber)?.intValue
        #else
        return nil
        #endif
    }
    #endif
}

/// Times how fast this computer can read its memory with a few threads at once.
enum MemoryTimer {
    static func read(megabytes: Int = 256, rounds: Int = 2) -> Double? {
        let words = megabytes << 17
        let threads = max(2, min(4, ProcessInfo.processInfo.activeProcessorCount))
        let memory = UnsafeMutablePointer<SIMD4<UInt64>>.allocate(capacity: words / 4)
        defer { memory.deallocate() }
        memory.initialize(repeating: SIMD4(repeating: 1), count: words / 4)
        let totals = UnsafeMutablePointer<UInt64>.allocate(capacity: threads)
        defer { totals.deallocate() }
        let share = words / 4 / threads
        var best = Double.infinity
        for _ in 0..<rounds {
            let start = DispatchTime.now().uptimeNanoseconds
            DispatchQueue.concurrentPerform(iterations: threads) { t in
                var sum = SIMD4<UInt64>(repeating: 0)
                for i in (t * share)..<((t + 1) * share) { sum &+= memory[i] }
                totals[t] = sum[0] &+ sum[1] &+ sum[2] &+ sum[3]
            }
            best = min(best, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9)
        }
        // Checking the total also stops the compiler from dropping the loop.
        guard (0..<threads).reduce(0, { $0 &+ totals[$1] }) == UInt64(share * 4 * threads), best > 0 else { return nil }
        return Double(share * threads * 32) / best / 1e9
    }
}
