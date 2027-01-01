import Darwin
import Foundation

/// Protect every resource, even when the optional CLI listener is disabled.
/// Keep the file in place: unlinking a locked inode would let another copy
/// create a new file while the old owner still holds its descriptors.
final class SessionLease {
    enum Failure: Error { case inUse, unavailable }
    private let descriptor: Int32
    let interrupted: Bool

    static func acquire(markRunning: Bool = true) throws -> SessionLease {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        return try SessionLease(directory: support.appending(path: "Caffeinate", directoryHint: .isDirectory), markRunning: markRunning)
    }

    init(directory: URL, markRunning: Bool = true) throws {
        let path = directory.path
        guard mkdir(path, 0o700) == 0 || errno == EEXIST else { throw Failure.unavailable }
        let folder = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard folder >= 0 else { throw Failure.unavailable }
        defer { close(folder) }
        var info = stat()
        guard fstat(folder, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
            throw Failure.unavailable
        }
        let fd = openat(folder, "session.lock", O_CREAT | O_RDWR | O_NONBLOCK | O_EXLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw errno == EWOULDBLOCK ? Failure.inUse : Failure.unavailable }
        var marker: UInt8 = 0
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_mode & 0o077 == 0, info.st_size <= 1,
              pread(fd, &marker, 1, 0) == info.st_size, marker <= 1 else {
            close(fd)
            throw Failure.unavailable
        }
        descriptor = fd
        interrupted = marker == 1
        if markRunning { try beginSession() }
    }

    /// Registration and preflight checks must preserve the previous exit marker.
    func beginSession() throws { try setRunning(true) }

    private func setRunning(_ running: Bool) throws {
        var marker: UInt8 = running ? 1 : 0
        guard pwrite(descriptor, &marker, 1, 0) == 1, fsync(descriptor) == 0 else { throw Failure.unavailable }
    }

    func markCleanExit() { try? setRunning(false) }

    deinit { close(descriptor) }
}
