import Foundation
import Darwin

// What the running app hands the terminal view: its latest sample plus the
// histories behind the dashboard charts, so a newly opened terminal view shows
// the same two minutes the menu bar has already seen.
struct Snapshot: Codable {
    // Bump when a field changes meaning; a client that sees another format
    // samples locally rather than misreading the app.
    static let currentFormat = 1
    var format = Snapshot.currentFormat
    var metrics: Metrics
    var cpuHistory: [Double] = []
    var memoryHistory: [Double] = []
    var gpuHistory: [Double] = []
    var interval: Double = 2
    var paused = false
    var chip = ""
    var coreDescription = ""
    var gpuCores: Int?
}

// The per-user temporary directory (/var/folders/…/T) is mode 0700, so only
// this user can reach the socket. Use confstr rather than $TMPDIR, because a
// terminal's environment and a login-item app's can disagree.
func snapshotSocketPath() -> String? {
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count) > 0 else { return nil }
    let path = URL(fileURLWithPath: String(cString: buffer)).appendingPathComponent("io.github.ballardcm.MyStat.sock").path
    return path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) ? path : nil
}

private func socketAddress(_ path: String) -> sockaddr_un? {
    var address = sockaddr_un()
    let capacity = MemoryLayout.size(ofValue: address.sun_path)
    guard path.utf8.count < capacity else { return nil }
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
        raw.copyBytes(from: path.utf8)
        raw[path.utf8.count] = 0
    }
    return address
}

// A local Unix-domain socket, not a network listener: each connection receives
// one JSON snapshot and is closed. The server does no work until a terminal
// view connects, so an app with no terminal view open pays only for an idle
// file descriptor.
final class SnapshotServer: @unchecked Sendable {
    private let path: String
    private let provider: () -> Data?
    private let providerQueue: DispatchQueue
    private let queue = DispatchQueue(label: "io.github.ballardcm.MyStat.snapshot", qos: .utility)
    private var listener: Int32 = -1
    private var source: DispatchSourceRead?

    // The provider runs on providerQueue, which for the app is the main queue
    // that owns the monitor's state.
    init(path: String, providerQueue: DispatchQueue = .main, provider: @escaping () -> Data?) {
        self.path = path
        self.providerQueue = providerQueue
        self.provider = provider
    }

    @discardableResult
    func start() -> Bool {
        guard listener < 0, var address = socketAddress(path) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        // Only one app instance survives launch, so a leftover file is from a
        // copy that exited without cleaning up.
        unlink(path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 4) == 0 else { close(fd); unlink(path); return false }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        listener = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.accept() }
        source.setCancelHandler { close(fd) }
        self.source = source
        source.resume()
        return true
    }

    func stop() {
        guard listener >= 0 else { return }
        source?.cancel(); source = nil
        listener = -1
        unlink(path)
    }

    deinit { stop() }

    private func accept() {
        while true {
            let client = Darwin.accept(listener, nil, nil)
            guard client >= 0 else { return }
            // The directory already limits access to this user; checking the
            // peer costs nothing and keeps that true if the path ever moves.
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else { close(client); continue }
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 1, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            providerQueue.async { [weak self] in
                let data = self?.provider()
                self?.queue.async {
                    if let data { writeAll(client, data) }
                    close(client)
                }
            }
        }
    }
}

private func writeAll(_ fd: Int32, _ data: Data) {
    data.withUnsafeBytes { raw in
        guard var pointer = raw.baseAddress else { return }
        var remaining = raw.count
        while remaining > 0 {
            let written = write(fd, pointer, remaining)
            if written < 0 && errno == EINTR { continue }
            guard written > 0 else { return }
            pointer += written; remaining -= written
        }
    }
}

// Returns nil when no app is listening, it answers slowly, or it speaks
// another snapshot format; the caller then samples on its own.
func fetchSnapshot(path: String, timeout: TimeInterval = 0.5) -> Snapshot? {
    guard var address = socketAddress(path) else { return nil }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    var wait = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard connected == 0 else { return nil }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 16_384)
    while data.count < 4_000_000 {
        let count = read(fd, &buffer, buffer.count)
        if count < 0 && errno == EINTR { continue }
        guard count > 0 else { break }
        data.append(buffer, count: count)
    }
    guard let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
          snapshot.format == Snapshot.currentFormat else { return nil }
    return snapshot
}
