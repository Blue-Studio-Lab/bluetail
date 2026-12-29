import AppKit
import IOKit.pwr_mgt

final class Stats {
    private var last: (busy: Double, all: Double) = (0, 0)
    private let lock = NSLock()

    func read() -> [String: Any] {
        var cpu = host_cpu_load_info(), n = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / 4)
        let host = mach_host_self()
        withUnsafeMutablePointer(to: &cpu) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { _ = host_statistics(host, HOST_CPU_LOAD_INFO, $0, &n) }
        }
        let t = cpu.cpu_ticks, idle = Double(t.2), busy = Double(t.0) + Double(t.1) + Double(t.3)
        lock.lock()
        let all = busy + idle, da = all - last.all, db = busy - last.busy
        last = (busy, all)
        lock.unlock()
        var vm = vm_statistics64(), m = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / 4)
        withUnsafeMutablePointer(to: &vm) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(m)) { _ = host_statistics64(host, HOST_VM_INFO64, $0, &m) }
        }
        // The same sum Activity Monitor calls "Memory used".
        let used = (UInt64(vm.internal_page_count) - min(UInt64(vm.purgeable_count), UInt64(vm.internal_page_count)) + UInt64(vm.wire_count) + UInt64(vm.compressor_page_count)) * UInt64(vm_kernel_page_size)
        let v = try? URL(fileURLWithPath: "/System/Volumes/Data").resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey])
        let total = v?.volumeTotalCapacity ?? 0
        var boot = timeval(), size = MemoryLayout<timeval>.size
        sysctlbyname("kern.boottime", &boot, &size, nil, 0)
        var load = [Double](repeating: 0, count: 3)
        getloadavg(&load, 3)
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return ["cpu": da > 0 ? max(0, min(1, db / da)) : 0, "cores": ProcessInfo.processInfo.processorCount, "load": load[0],
                "mem": used, "maxmem": ProcessInfo.processInfo.physicalMemory, "disk": total - (v?.volumeAvailableCapacity ?? 0), "maxdisk": total,
                "uptime": Int(Date().timeIntervalSince1970) - boot.tv_sec, "os": "macOS \(os.majorVersion).\(os.minorVersion)",
                "locked": Session.locked, "canSee": Session.canSee, "canType": AXIsProcessTrusted()]
    }
}

enum Session {
    static var testPattern = false
    static var canSee: Bool { testPattern || CGPreflightScreenCaptureAccess() }
    static var locked: Bool { (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false }

    static func wake() {
        var id = IOPMAssertionID(0)
        IOPMAssertionDeclareUserActivity("BLUETAIL" as CFString, kIOPMUserActiveLocal, &id)
    }

    static func lock() -> Bool {
        guard let h = dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_LAZY), let f = dlsym(h, "SACLockScreenImmediate") else { return false }
        return unsafeBitCast(f, to: (@convention(c) () -> Int32).self)() == 0
    }
}
