import Foundation

// The Swift app owns the screen and keyboard permissions; the Go service owns the network. The app
// starts the service and they talk over its stdin and stdout, so no other program can join in.

enum Frame { static let json: UInt8 = 0x01, video: UInt8 = 0x10, input: UInt8 = 0x12, ack: UInt8 = 0x13, sound: UInt8 = 0x14 }

extension Data {
    mutating func be<T: FixedWidthInteger>(_ v: T) { Swift.withUnsafeBytes(of: v.bigEndian) { append(contentsOf: $0) } }
    mutating func be(_ v: Float) { be(v.bitPattern) }
    func u32(_ at: Int) -> UInt32 { (0..<4).reduce(0) { $0 << 8 | UInt32(self[startIndex + at + $1]) } }
    func u16(_ at: Int) -> UInt16 { UInt16(self[startIndex + at]) << 8 | UInt16(self[startIndex + at + 1]) }
    func f32(_ at: Int) -> Float { Float(bitPattern: u32(at)) }
}

final class ServicePipe {
    var onFrame: ((UInt8, Data) -> Void)?
    var onExit: ((Int32) -> Void)?
    private(set) var pid: pid_t = 0
    private var toChild: Int32 = -1
    private let lock = NSLock()

    func start(_ path: String, _ args: [String]) throws {
        var down: [Int32] = [0, 0], up: [Int32] = [0, 0]
        guard pipe(&down) == 0, pipe(&up) == 0 else { throw POSIXError(.EMFILE) }
        var fa: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fa)
        defer { posix_spawn_file_actions_destroy(&fa) }
        posix_spawn_file_actions_adddup2(&fa, down[0], 0)
        posix_spawn_file_actions_adddup2(&fa, up[1], 1)
        posix_spawn_file_actions_addinherit_np(&fa, 2)
        var at: posix_spawnattr_t?
        posix_spawnattr_init(&at)
        defer { posix_spawnattr_destroy(&at) }
        posix_spawnattr_setflags(&at, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        // The service answers for itself: terminals opened from the phone must not inherit this
        // app's Screen Recording and Accessibility permissions.
        if let f = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_spawnattrs_setdisclaim") {
            typealias F = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
            _ = unsafeBitCast(f, to: F.self)(&at, 1)
        }
        var argv: [UnsafeMutablePointer<CChar>?] = ([path] + args).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        let e = posix_spawn(&pid, path, &fa, &at, &argv, environ)
        close(down[0]); close(up[1])
        guard e == 0 else { close(down[1]); close(up[0]); throw POSIXError(POSIXErrorCode(rawValue: e) ?? .EIO) }
        toChild = down[1]
        let from = up[0], child = pid
        Thread.detachNewThread { [weak self] in
            Thread.current.qualityOfService = .userInteractive
            while let h = Self.read(from, 5) {
                let n = Int(h.u32(0))
                guard n >= 1, n <= 2 << 20, let b = Self.read(from, n - 1) else { break }
                self?.onFrame?(h[4], b)
            }
            var st: Int32 = 0
            close(from)
            waitpid(child, &st, 0)
            self?.onExit?(st)
        }
    }

    private static func read(_ fd: Int32, _ n: Int) -> Data? {
        var d = Data(count: n)
        var got = 0
        while got < n {
            let r = d.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + got, n - got) }
            if r <= 0 { if r < 0 && errno == EINTR { continue }; return nil }
            got += r
        }
        return d
    }

    func send(_ type: UInt8, _ body: Data) {
        var h = Data(capacity: 5)
        h.be(UInt32(body.count + 1)); h.append(type)
        lock.lock(); defer { lock.unlock() }
        for part in [h, body] where !part.isEmpty {
            part.withUnsafeBytes { p in
                var at = 0
                while at < p.count {
                    let r = write(toChild, p.baseAddress! + at, p.count - at)
                    if r <= 0 { if r < 0 && errno == EINTR { continue }; return }
                    at += r
                }
            }
        }
    }

    func send(json: [String: Any]) {
        if let d = try? JSONSerialization.data(withJSONObject: json) { send(Frame.json, d) }
    }
}
