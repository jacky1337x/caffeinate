import CryptoKit
import Darwin
import Foundation

enum ConfigFileError: LocalizedError, Equatable {
    case missing, conflict, noBackup, tooLarge, unsafePath, unavailable

    var errorDescription: String? {
        switch self {
        case .missing: String(localized: "No configuration file was found.")
        case .conflict: String(localized: "The configuration changed or is busy. Reload it and try again.")
        case .noBackup: String(localized: "No earlier valid configuration is available.")
        case .tooLarge: String(localized: "The configuration exceeds the 1 MiB limit.")
        case .unsafePath: String(localized: "Use a regular file and a configuration directory without symbolic links.")
        case .unavailable: String(localized: "The configuration could not be accessed. Check permissions and free space.")
        }
    }
}

extension ConfigDocument {
    /// Include comments and whitespace so a GUI write cannot silently discard editor changes.
    var revision: String { Self.revision(of: data) }

    fileprivate static func revision(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

struct ConfigFile: Sendable {
    let url: URL

    init(url: URL) { self.url = url }

    static var standard: Self {
        Self(url: FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/caffeinate/config.jsonc"))
    }

    var backupURL: URL { url.appendingPathExtension("backup") }
    var lastGoodURL: URL { url.appendingPathExtension("last-good") }

    func read() throws -> ConfigDocument {
        try ConfigDocument(data: contents(of: url))
    }

    func readLastGood() throws -> ConfigDocument {
        try ConfigDocument(data: contents(of: lastGoodURL))
    }

    func currentRevision() throws -> String {
        try ConfigDocument.revision(of: contents(of: url))
    }

    private func contents(of file: URL) throws -> Data {
        try inDirectory { directory in
            guard let data = try directory.read(file.lastPathComponent) else { throw ConfigFileError.missing }
            return data
        }
    }

    @discardableResult
    func createIfNeeded(_ initial: ConfigDocument) throws -> ConfigDocument {
        try inDirectory(writing: true, create: true) { directory in
            let data = try directory.read(url.lastPathComponent)
            let doc = try data.map { try ConfigDocument(data: $0) } ?? initial
            try commit(doc, replacing: data, in: directory)
            return doc
        }
    }

    func accept(_ doc: ConfigDocument) throws {
        try inDirectory(writing: true) { directory in
            guard try directory.read(url.lastPathComponent) == doc.data else { throw ConfigFileError.conflict }
            try commit(doc, replacing: doc.data, in: directory)
        }
    }

    @discardableResult
    func update(_ changes: [String: String], expectedRevision: String) throws -> ConfigDocument {
        try inDirectory(writing: true) { directory in
            let data = try current(in: directory, expectedRevision: expectedRevision)
            let doc = try ConfigDocument(data: data).updating(changes)
            try commit(doc, replacing: data, in: directory)
            return doc
        }
    }

    func saveRules(_ rules: [AutomationRule], expectedRevision: String) throws -> ConfigDocument {
        try inDirectory(writing: true) { directory in
            let data = try current(in: directory, expectedRevision: expectedRevision)
            let doc = try ConfigDocument(data: data).replacingRules(rules)
            try commit(doc, replacing: data, in: directory)
            return doc
        }
    }

    func saveWorkDisplays(_ profiles: [WorkDisplayProfile], expectedRevision: String) throws -> ConfigDocument {
        try inDirectory(writing: true) { directory in
            let data = try current(in: directory, expectedRevision: expectedRevision)
            let doc = try ConfigDocument(data: data).replacingWorkDisplays(profiles)
            try commit(doc, replacing: data, in: directory)
            return doc
        }
    }

    func rollbackCandidate() throws -> ConfigDocument {
        try inDirectory { directory in
            guard let data = try directory.read(url.lastPathComponent) else { throw ConfigFileError.missing }
            return try rollbackCandidate(in: directory, current: data)
        }
    }

    @discardableResult
    func rollback(expectedRevision: String, expectedCandidate: String? = nil) throws -> ConfigDocument {
        try inDirectory(writing: true) { directory in
            let data = try current(in: directory, expectedRevision: expectedRevision)
            let doc = try rollbackCandidate(in: directory, current: data)
            guard expectedCandidate == nil || expectedCandidate == doc.revision else { throw ConfigFileError.conflict }
            try commit(doc, replacing: data, in: directory)
            return doc
        }
    }

    private func rollbackCandidate(in directory: Directory, current: Data) throws -> ConfigDocument {
        // A new edit may not have passed the app's reload step yet.
        for source in [lastGoodURL, backupURL] {
            guard let candidate = try directory.read(source.lastPathComponent), candidate != current,
                  let doc = try? ConfigDocument(data: candidate) else { continue }
            return doc
        }
        throw ConfigFileError.noBackup
    }

    private func current(in directory: Directory, expectedRevision: String) throws -> Data {
        guard let data = try directory.read(url.lastPathComponent) else { throw ConfigFileError.missing }
        guard ConfigDocument.revision(of: data) == expectedRevision else { throw ConfigFileError.conflict }
        return data
    }

    /// Only validated bytes enter history. Repeated reloads do not rotate away
    /// the previous revision or generate a stream of new file notifications.
    private func commit(_ doc: ConfigDocument, replacing data: Data?, in directory: Directory) throws {
        let last = try directory.read(lastGoodURL.lastPathComponent)
        let previous = data == doc.data || data == nil ? last : data
        var writes: [(name: String, data: Data)] = []
        if let previous, previous != doc.data, (try? ConfigDocument(data: previous)) != nil {
            writes.append((backupURL.lastPathComponent, previous))
        }
        if data != doc.data { writes.append((url.lastPathComponent, doc.data)) }
        if last != doc.data { writes.append((lastGoodURL.lastPathComponent, doc.data)) }
        guard !writes.isEmpty else { return }
        try directory.install(writes, checking: url.lastPathComponent, expected: data)
    }

    /// Pin the directory across the transaction. All participants lock a stable
    /// sidecar because replacing the JSONC file changes its inode.
    private func inDirectory<T>(writing: Bool = false, create: Bool = false,
                                _ body: (Directory) throws -> T) throws -> T {
        guard url.isFileURL, !url.path.contains("\0"), !url.hasDirectoryPath,
              !["", ".", ".."].contains(url.lastPathComponent) else { throw ConfigFileError.unsafePath }
        let folder = url.deletingLastPathComponent()
        if create {
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            } catch { throw ConfigFileError.unavailable }
        }
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Directory.failure(errno) }
        defer { close(fd) }
        let directory = Directory(fd: fd)
        if !writing { return try body(directory) }
        let lock = openat(fd, ".\(url.lastPathComponent).lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw Directory.failure(errno) }
        defer { close(lock) }
        try directory.checkRegularFile(lock)
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw ConfigFileError.conflict }
        return try body(directory)
    }

    private struct Directory {
        static let limit = 1_048_576
        let fd: Int32

        static func failure(_ code: Int32) -> ConfigFileError {
            switch code {
            case ENOENT: .missing
            case ENOTDIR, ELOOP, EISDIR: .unsafePath
            case EEXIST: .conflict
            default: .unavailable
            }
        }

        func checkRegularFile(_ file: Int32) throws {
            var info = stat()
            guard fstat(file, &info) == 0 else { throw ConfigFileError.unavailable }
            guard info.st_mode & S_IFMT == S_IFREG else { throw ConfigFileError.unsafePath }
            guard info.st_size <= Self.limit else { throw ConfigFileError.tooLarge }
        }

        func read(_ name: String) throws -> Data? {
            let file = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if file < 0 && errno == ENOENT { return nil }
            guard file >= 0 else { throw Self.failure(errno) }
            defer { close(file) }
            try checkRegularFile(file)
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
            var data = Data()
            // Also bound concurrent appends after fstat.
            while data.count <= Self.limit {
                let chunk: Data?
                do { chunk = try handle.read(upToCount: min(Self.limit + 1 - data.count, 65536)) }
                catch { throw ConfigFileError.unavailable }
                guard let chunk, !chunk.isEmpty else { return data }
                data.append(chunk)
            }
            throw ConfigFileError.tooLarge
        }

        func install(_ writes: [(name: String, data: Data)], checking primary: String, expected: Data?) throws {
            var pending: [(file: String, name: String)] = []
            defer { for item in pending { unlinkat(fd, item.file, 0) } }
            // Finish all writes before publishing the backup, primary and last-good files.
            for (name, data) in writes {
                guard data.count <= Self.limit else { throw ConfigFileError.tooLarge }
                var info = stat()
                if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                    guard info.st_mode & S_IFMT == S_IFREG else { throw ConfigFileError.unsafePath }
                } else if errno != ENOENT {
                    throw Self.failure(errno)
                }
                let temp = ".caffeinate-\(UUID().uuidString).tmp"
                let file = openat(fd, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard file >= 0 else { throw Self.failure(errno) }
                pending.append((temp, name))
                defer { close(file) }
                let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
                do {
                    try handle.write(contentsOf: data)
                    try handle.synchronize()
                } catch { throw ConfigFileError.unavailable }
            }
            // Editors outside the cooperative lock may have saved during staging.
            guard try read(primary) == expected else { throw ConfigFileError.conflict }
            for item in pending {
                let flags = item.name == primary && expected == nil ? UInt32(RENAME_EXCL) : 0
                guard renameatx_np(fd, item.file, fd, item.name, flags) == 0 else { throw Self.failure(errno) }
            }
        }
    }
}
