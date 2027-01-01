import CaffeinateCore
import Foundation

/// The UI test runner hosts the real transport, with no Mac hardware or persistent identity.
struct SimulatedMac: Sendable {
    static let name = "Simulator Mac"
    private let server: CaffeinateServer
    private let state: State

    init(name: String = Self.name, withHostedRelay: Bool = false, clockOffset: TimeInterval = 0) {
        let relay = withHostedRelay ? RelayConfiguration.automaticHosted() : nil
        let trust = TrustStore(storage: InMemorySecureStorage())
        let state = State(id: trust.localIdentity().deviceId, name: name, clockOffset: clockOffset)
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

    /// Push through the authenticated session, including when sharing ends.
    func pushMonitoring(cpuPercent: Double?) async {
        server.broadcastStatus(await state.advanceMonitoring(cpuPercent: cpuPercent))
    }

    private actor State {
        let id: UUID
        let name: String
        var syncCount = 0
        var lockCount = 0
        var lockedSince: Date?
        var mode: AwakeMode = .standard
        var strategy: ClamshellStrategy = .virtualDisplayOnLock
        var expiresAt: Date?

        private var clockOffset: TimeInterval
        private var now: Date { Date().addingTimeInterval(clockOffset) }
        private var monitoring: MonitoringSummary?

        init(id: UUID, name: String, clockOffset: TimeInterval) {
            self.id = id
            self.name = name
            self.clockOffset = clockOffset
        }

        func advanceMonitoring(cpuPercent: Double?) -> MacPowerSnapshot {
            // Pairing and subsequent commands use this same clock. Advance
            // the simulated Mac without waiting two real seconds per sample.
            clockOffset += 2
            let timestamp = now
            monitoring = cpuPercent.map { cpu in
                MonitoringSummary(
                    sampledAt: timestamp, cpuPercent: cpu,
                    usedMemoryBytes: UInt64((17 + 1.5 * sin(clockOffset / 12)) * 1_073_741_824),
                    totalMemoryBytes: 32 * 1_073_741_824,
                    receivedBytesPerSecond: (6 + 4 * sin(clockOffset / 5)) * 1_000_000,
                    sentBytesPerSecond: (2 + cos(clockOffset / 3)) * 1_000_000,
                    runningTasks: nil, waitingTasks: nil, failedTasks: nil, staleTasks: nil,
                    activeAlerts: [], displayInterruptions: 0, disconnectedDisplays: 0
                )
            }
            return snapshot(at: timestamp)
        }

        func handle(_ command: RemoteCommand) -> (ok: Bool, message: String?, snapshot: MacPowerSnapshot) {
            switch command {
            case .getStatus:
                syncCount += 1
            case .lockScreen:
                lockCount += 1
                lockedSince = now
            case let .setAwake(newMode, duration, newStrategy):
                guard newStrategy?.usesSystemDisableSleep != true else { return (false, nil, snapshot()) }
                mode = newMode
                if let newStrategy { strategy = newStrategy }
                if let duration { expiresAt = duration.timeInterval.map { now.addingTimeInterval($0) } }
                if mode == .off { expiresAt = nil }
            case .ping:
                break
            default:
                return (false, nil, snapshot())
            }
            return (true, nil, snapshot())
        }

        func snapshot(at timestamp: Date? = nil) -> MacPowerSnapshot {
            MacPowerSnapshot(
                deviceId: id, hostName: name, modelIdentifier: "TestMac1,1", osVersion: "27.3",
                timestamp: timestamp ?? now,
                awakeMode: mode, clamshellStrategy: strategy, displayAssertionActive: false,
                idleAssertionActive: mode != .off,
                virtualDisplayActive: mode == .clamshellShield && (strategy == .virtualDisplayAlways || lockedSince != nil),
                systemSleepDisabled: false, expiresAt: expiresAt, isScreenLocked: lockedSince != nil,
                lockedSince: lockedSince, idleSeconds: 12, isClamshellClosed: false,
                isOnACPower: true, batteryPercent: 100, isCharging: false, autoRevertOnBattery: true,
                displays: [], recentEvents: [], displayDropoutCount: 0, connectedClientsCount: 1, pairedClientsCount: 1,
                monitoring: monitoring
            )
        }
    }
}
