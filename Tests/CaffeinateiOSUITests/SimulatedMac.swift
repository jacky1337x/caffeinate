import CaffeinateCore
import Foundation

/// The UI test runner hosts the real transport, with no Mac hardware or persistent identity.
struct SimulatedMac: Sendable {
    static let name = "Simulator Mac"
    private let server: CaffeinateServer
    private let state: State

    init(name: String = Self.name, withHostedRelay: Bool = false) {
        let relay = withHostedRelay ? RelayConfiguration.automaticHosted() : nil
        let trust = TrustStore(storage: InMemorySecureStorage())
        let state = State(id: trust.localIdentity().deviceId, name: name)
        self.state = state
        server = CaffeinateServer(serverName: name, trustStore: trust, advertiseBonjour: false,
                                  snapshotProvider: { await state.snapshot() },
                                  commandHandler: { command, _ in await state.handle(command) },
                                  callbacks: .init(hostedRelay: { _ in relay }))
    }

    var syncCount: Int { get async { await state.syncCount } }
    var lockCount: Int { get async { await state.lockCount } }

    func start() async throws -> String {
        try server.start(loopbackOnly: true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while server.currentPort == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let port = server.currentPort else { throw URLError(.timedOut) }
        // Never use the LAN hint from the simulator's network interface.
        let code = server.beginPairingSession()
        return try PairingPayload(version: code.version, serverId: code.serverId, serverName: code.serverName,
                                  serverIdentityPublicKey: code.serverIdentityPublicKey,
                                  pairingSecret: code.pairingSecret, hostHint: "127.0.0.1",
                                  portHint: port, expiresAt: code.expiresAt).toURIString()
    }

    func stop() { server.stop() }

    private actor State {
        let id: UUID
        let name: String
        var syncCount = 0
        var lockCount = 0
        var lockedSince: Date?
        var mode: AwakeMode = .standard
        var strategy: ClamshellStrategy = .virtualDisplayOnLock
        var expiresAt: Date?

        init(id: UUID, name: String) { self.id = id; self.name = name }

        func handle(_ command: RemoteCommand) -> (ok: Bool, message: String?, snapshot: MacPowerSnapshot) {
            switch command {
            case .getStatus:
                syncCount += 1
            case .lockScreen:
                lockCount += 1
                lockedSince = Date()
            case let .setAwake(newMode, duration, newStrategy):
                guard newStrategy?.usesSystemDisableSleep != true else { return (false, nil, snapshot()) }
                mode = newMode
                if let newStrategy { strategy = newStrategy }
                if let duration { expiresAt = duration.timeInterval.map { Date().addingTimeInterval($0) } }
                if mode == .off { expiresAt = nil }
            case .ping:
                break
            default:
                return (false, nil, snapshot())
            }
            return (true, nil, snapshot())
        }

        func snapshot() -> MacPowerSnapshot {
            MacPowerSnapshot(
                deviceId: id, hostName: name, modelIdentifier: "TestMac1,1", osVersion: "27.3",
                awakeMode: mode, clamshellStrategy: strategy, displayAssertionActive: false,
                idleAssertionActive: mode != .off,
                virtualDisplayActive: mode == .clamshellShield && (strategy == .virtualDisplayAlways || lockedSince != nil),
                systemSleepDisabled: false, expiresAt: expiresAt, isScreenLocked: lockedSince != nil,
                lockedSince: lockedSince, idleSeconds: 12, isClamshellClosed: false,
                isOnACPower: true, batteryPercent: 100, isCharging: false, autoRevertOnBattery: true,
                displays: [], recentEvents: [], displayDropoutCount: 0, connectedClientsCount: 1, pairedClientsCount: 1
            )
        }
    }
}
