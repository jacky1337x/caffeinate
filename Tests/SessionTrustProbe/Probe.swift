import CaffeinateCore
import Foundation
import Security

// File-based keychain calls are deprecated, but support an explicit disposable
// keychain without modifying a login keychain, the default or any search list.
// Keep them isolated in this test executable. Never pass a nil SecKeychain.
@available(macOS, deprecated: 10.10, message: "Only for this private file-based Keychain test.")
private final class FixtureStorage: SecureKeyStorage, @unchecked Sendable {
    private let keychain: SecKeychain
    private let service = "com.caffeinate.test.trust"
    private let writable: Bool

    init(path: String, password: Data, create: Bool) throws {
        guard !path.contains("/login.keychain"), password.count == 32 else { throw Probe.Failure.fixture }
        var handle: SecKeychain?
        let status = password.withUnsafeBytes { buffer in
            if create {
                return SecKeychainCreate(path, UInt32(buffer.count), buffer.baseAddress, false, nil, &handle)
            }
            let result = SecKeychainOpen(path, &handle)
            guard result == errSecSuccess, let handle else { return result }
            return SecKeychainUnlock(handle, UInt32(buffer.count), buffer.baseAddress, true)
        }
        guard status == errSecSuccess, let handle else { throw KeychainError.osStatus(status) }
        keychain = handle
        writable = create
    }

    func loadData(for key: String) throws -> Data? {
        var length: UInt32 = 0
        var bytes: UnsafeMutableRawPointer?
        let status = SecKeychainFindGenericPassword(keychain, UInt32(service.utf8.count), service,
                                                    UInt32(key.utf8.count), key, &length, &bytes, nil)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes else { throw KeychainError.osStatus(status) }
        defer { SecKeychainItemFreeContent(nil, bytes) }
        return Data(bytes: bytes, count: Int(length))
    }

    func saveData(_ data: Data, for key: String) throws {
        guard writable else { throw Probe.Failure.fixture }
        let status = data.withUnsafeBytes { buffer in
            SecKeychainAddGenericPassword(keychain, UInt32(service.utf8.count), service,
                                          UInt32(key.utf8.count), key, UInt32(buffer.count), buffer.baseAddress!, nil)
        }
        guard status == errSecSuccess else { throw KeychainError.osStatus(status) }
    }

    func deleteData(for key: String) throws { throw Probe.Failure.fixture }
}

@main
@available(macOS, deprecated: 10.10, message: "Only for this private file-based Keychain test.")
struct Probe {
    enum Failure: Error { case fixture, restore }

    private struct Expected: Codable {
        let id: UUID
        let password: Data
        let macID: UUID
        let macPublicKey: Data
        let peer: PairedPeer
    }

    static func main() {
        do {
            guard SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { throw Failure.fixture }
            if CommandLine.arguments.count == 1 { try check() }
            else { try restore() }
        } catch {
            if case KeychainError.osStatus(let status) = error {
                print("Isolated Keychain check failed (OSStatus \(status)).")
            } else {
                print("Isolated Keychain check failed.")
            }
            exit(EXIT_FAILURE)
        }
    }

    private static func directory(_ id: UUID) -> URL {
        FileManager.default.temporaryDirectory.appending(path: "caffeinate-trust-" + id.uuidString)
    }

    private static func check() throws {
        let id = UUID()
        let folder = directory(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let password = SecureRandom.bytes(count: 32)
        let storage = try FixtureStorage(path: folder.appending(path: "fixture.keychain").path,
                                         password: password, create: true)
        let primary = try TrustStore(validating: storage, defaults: nil, allowCreation: true)
        let identity = try primary.prepareIdentity()
        let peer = PairedPeer(id: UUID(), name: "Fixture", identityPublicKey: DeviceIdentity().publicKeyData)
        primary.upsertPeer(peer)
        let expected = Expected(id: id, password: password, macID: identity.deviceId,
                                macPublicKey: identity.publicKeyData, peer: peer)
        let child = Process()
        child.executableURL = Bundle.main.executableURL
        child.arguments = ["--restore"]
        let channel = Pipe()
        child.standardInput = channel
        try child.run()
        try channel.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(expected))
        try channel.fileHandleForWriting.close()
        child.waitUntilExit()
        guard child.terminationStatus == 0 else { throw Failure.restore }
        print("Private Keychain passed. A second process restored the identity and paired device.")
    }

    private static func restore() throws {
        let expected = try JSONDecoder().decode(Expected.self, from: FileHandle.standardInput.readDataToEndOfFile())
        let path = directory(expected.id).appending(path: "fixture.keychain").path
        let storage = try FixtureStorage(path: path, password: expected.password, create: false)
        let restored = try TrustStore(restoring: storage)
        let identity = try restored.prepareIdentity()
        guard identity.deviceId == expected.macID, identity.publicKeyData == expected.macPublicKey,
              restored.allPeers() == [expected.peer] else { throw Failure.restore }
    }
}
