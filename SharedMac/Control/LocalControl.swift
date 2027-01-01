import CryptoKit
import Darwin
import Foundation

private enum ControlError: LocalizedError {
    case unavailable, inUse, unsafeEndpoint, tooLarge, timeout, disconnected

    var errorDescription: String? {
        switch self {
        case .unavailable: String(localized: "Caffeinate is unavailable. Open the Mac app and check that CLI access is enabled.")
        case .inUse: String(localized: "Another Caffeinate instance is using this configuration.")
        case .unsafeEndpoint: String(localized: "Could not verify the local Caffeinate endpoint.")
        case .tooLarge: String(localized: "The local message exceeds 256 KiB.")
        case .timeout: String(localized: "The local request timed out. Its result is unknown.")
        case .disconnected: String(localized: "The Mac app closed the connection. The request result is unknown.")
        }
    }
}

/// Both programs derive the same address without trusting an inherited TMPDIR.
/// A different configuration selects an independent app instance.
private func controlPath(_ configURL: URL) throws -> String {
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    let size = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
    guard size > 1, size <= buffer.count else { throw ControlError.unsafeEndpoint }
    let directory = String(decoding: buffer.prefix(size - 1).map(UInt8.init(bitPattern:)), as: UTF8.self)
    var info = stat()
    guard lstat(directory, &info) == 0, info.st_uid == geteuid(),
          info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0 else {
        throw ControlError.unsafeEndpoint
    }
    let digest = SHA256.hash(data: Data(configURL.standardizedFileURL.path.utf8))
    let token = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    return URL(fileURLWithPath: directory).appendingPathComponent("caff-\(token).sock").path
}

private func withAddress(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) throws -> Int32 {
    var address = sockaddr_un()
    let bytes = Array(path.utf8) + [0]
    guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw ControlError.unsafeEndpoint }
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
    return withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
}

/// One length-prefixed request and one response. The fixed deadline also bounds
/// clients that trickle bytes without completing a frame.
private final class ControlSocket: Sendable {
    static let limit = 256 * 1024
    let fd: Int32
    private let deadline = ContinuousClock.now + .seconds(3)

    init(_ descriptor: Int32 = socket(AF_UNIX, SOCK_STREAM, 0)) throws {
        var yes: Int32 = 1
        guard descriptor >= 0 else { throw ControlError.unavailable }
        fd = descriptor
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes))) == 0 else {
            throw ControlError.unavailable
        }
    }

    deinit { close(fd) }

    func verifyPeer() throws {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else { throw ControlError.unsafeEndpoint }
    }

    func connect(to path: String) throws {
        let result = try withAddress(path) { Darwin.connect(fd, $0, $1) }
        if result != 0 {
            guard errno == EINPROGRESS else { throw ControlError.unavailable }
            try wait(for: POLLOUT)
            var error: Int32 = 0
            var size = socklen_t(MemoryLayout.size(ofValue: error))
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else {
                throw ControlError.unavailable
            }
        }
        try verifyPeer()
    }

    var canHandleRequest: Bool {
        var byte: UInt8 = 0
        return ContinuousClock.now < deadline && recv(fd, &byte, 1, MSG_PEEK) < 0 && errno == EAGAIN
    }

    func send(_ message: Data) throws {
        guard message.count <= Self.limit else { throw ControlError.tooLarge }
        var length = UInt32(message.count).bigEndian
        var frame = withUnsafeBytes(of: &length) { Data($0) }
        frame.append(message)
        try frame.withUnsafeBytes { bytes in
            try transfer(bytes.count, event: POLLOUT) { offset, size in
                Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), size)
            }
        }
    }

    func receive() throws -> Data {
        let header = try readBytes(4)
        let size = header.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
        guard size <= Self.limit else { throw ControlError.tooLarge }
        return try readBytes(size)
    }

    private func readBytes(_ size: Int) throws -> Data {
        var data = Data(count: size)
        try data.withUnsafeMutableBytes { bytes in
            try transfer(bytes.count, event: POLLIN) { offset, remaining in
                Darwin.read(fd, bytes.baseAddress!.advanced(by: offset), remaining)
            }
        }
        return data
    }

    private func transfer(_ size: Int, event: Int32, operation: (Int, Int) -> Int) throws {
        var offset = 0
        while offset < size {
            try wait(for: event)
            let count = operation(offset, size - offset)
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count > 0 else { throw ControlError.disconnected }
            offset += count
        }
    }

    private func wait(for event: Int32) throws {
        var descriptor = pollfd(fd: fd, events: Int16(event), revents: 0)
        while true {
            // Count sleep toward the deadline. Recheck after poll in case
            // data became readable while the machine was asleep.
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { throw ControlError.timeout }
            let ms = (remaining / .milliseconds(1)).rounded(.up)
            let result = poll(&descriptor, 1, Int32(ms))
            guard ContinuousClock.now < deadline else { throw ControlError.timeout }
            if result < 0 && errno == EINTR { continue }
            guard result > 0 else { throw result == 0 ? ControlError.timeout : ControlError.disconnected }
            return
        }
    }
}

/// Holding an exclusive lock across bind/listen prevents a second launch
/// from unlinking a live endpoint, even during the bind-to-listen interval.
private final class ControlBinding {
    let socket: ControlSocket
    private let path: String
    private let lock: Int32

    init(path: String) throws {
        let socket = try ControlSocket()
        let lockPath = path + ".lock"
        let lock = open(lockPath, O_CREAT | O_RDWR | O_NONBLOCK | O_EXLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw errno == EWOULDBLOCK ? ControlError.inUse : ControlError.unsafeEndpoint }
        do {
            var info = stat()
            if lstat(path, &info) == 0 {
                guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFSOCK,
                      unlink(path) == 0 else { throw ControlError.unsafeEndpoint }
            }
            guard try withAddress(path, { bind(socket.fd, $0, $1) }) == 0 else { throw ControlError.unavailable }
            guard chmod(path, 0o600) == 0, listen(socket.fd, 8) == 0 else {
                unlink(path)
                throw ControlError.unavailable
            }
        } catch {
            unlink(lockPath)
            close(lock)
            throw error
        }
        self.socket = socket
        self.path = path
        self.lock = lock
    }

    deinit {
        unlink(path)
        unlink(path + ".lock")
        close(lock)
    }
}

@MainActor
final class LocalControlServer {
    private let configURL: URL
    private let handler: @MainActor @Sendable (Data) -> Data
    private var binding: ControlBinding?
    private var source: (any DispatchSourceRead)?
    private var pending: [Int32: ControlSocket] = [:]
    private var replying = 0

    init(configURL: URL, handler: @escaping @MainActor @Sendable (Data) -> Data) {
        self.configURL = configURL
        self.handler = handler
    }

    func start() throws {
        guard binding == nil else { return }
        let binding = try ControlBinding(path: controlPath(configURL))
        let listener = binding.socket
        let source = DispatchSource.makeReadSource(fileDescriptor: listener.fd, queue: .main)
        source.setEventHandler { [weak self] in
            guard let self, self.binding?.socket === listener else { return }
            self.acceptRequest(listener)
        }
        source.setCancelHandler { withExtendedLifetime(listener) {} }
        self.binding = binding
        self.source = source
        source.activate()
    }

    func stop() {
        source?.cancel()
        source = nil
        binding = nil
        for socket in pending.values { shutdown(socket.fd, SHUT_RDWR) }
        pending.removeAll()
    }

    private func acceptRequest(_ listener: ControlSocket) {
        guard let socket = try? ControlSocket(accept(listener.fd, nil, nil)),
              pending.count + replying < 8, (try? socket.verifyPeer()) != nil else { return }
        pending[socket.fd] = socket
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let message = try? socket.receive()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pending.removeValue(forKey: socket.fd) === socket,
                      let message, socket.canHandleRequest else { return }
                // A configuration reload can stop the server from inside the
                // handler. Finish that response but cancel any unread requests.
                self.replying += 1
                let response = self.handler(message)
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    try? socket.send(response)
                    DispatchQueue.main.async { [weak self] in self?.replying -= 1 }
                }
            }
        }
    }
}

enum LocalControlClient {
    static func request(_ message: Data, configURL: URL) throws -> Data {
        guard message.count <= ControlSocket.limit else { throw ControlError.tooLarge }
        let socket = try ControlSocket()
        try socket.connect(to: controlPath(configURL))
        try socket.send(message)
        return try socket.receive()
    }
}
