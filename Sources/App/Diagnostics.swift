import Foundation

/// Measures frames per second over half-second windows.
struct FrameRateCounter {
    private var frames = 0
    private var windowStart: TimeInterval?
    private(set) var fps = 0

    mutating func tick(time: TimeInterval) {
        guard let start = windowStart else {
            windowStart = time
            return
        }
        frames += 1
        let elapsed = time - start
        if elapsed >= 0.5 {
            fps = Int((Double(frames) / elapsed).rounded())
            frames = 0
            windowStart = time
        }
    }
}

/// Process memory as the system accounts it (the same "footprint" Xcode's
/// memory gauge and jetsam use).
enum MemoryUsage {
    static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { infoPointer in
            infoPointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { reboundPointer in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), reboundPointer, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Int(info.phys_footprint / 1_048_576)
    }
}
