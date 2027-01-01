import AppKit
import Darwin
import Foundation
import Observation
import CaffeinateCore

/// Central macOS application state coordinating power assertions, virtual display keep-alive,
/// optional `pmset disablesleep`, system telemetry monitoring, and the LAN E2EE server.
@MainActor
@Observable
final class AppState {
    let configuration: ConfigurationSession?
    let layouts: WorkspaceLayouts
    let startup: StartupSettings
    let workDisplays: WorkDisplayManager
    @ObservationIgnored private var lastPolicyMode: AwakeMode?
    private(set) var cliProblem: String?
    @ObservationIgnored private var controlServer: LocalControlServer?

    // MARK: - User-Controlled State
    private var displaySelection = false
    private var modeSelection: AwakeMode = .clamshellShield
    private var strategySelection: ClamshellStrategy = .virtualDisplayOnLock
    private var automation = AutomationPolicy()
    private var restorationFailed = false

    var automationRules: [AutomationRule] { configuration?.document?.rules ?? [] }
    var matchedRuleIDs: [String] { automation.matchedIDs }
    var ruleSources: [String: String] { automation.sources }
    var awakeMode: AwakeMode { automation.mode ?? modeSelection }
    var clamshellStrategy: ClamshellStrategy { automation.strategy ?? strategySelection }
    var keepDisplayAwake: Bool { automation.display ?? displaySelection }
    var modeAfterTimer: AwakeMode {
        automation.modeAfterTimer(base: configuration?.preferences?.mode ?? .off)
    }
    var selectedDuration: AwakeDuration = .indefinite
    var expiresAt: Date? = nil
    private var batteryPreference = true
    var autoRevertOnBattery: Bool { batteryPreference || clamshellStrategy.usesSystemDisableSleep }
    var lanServerEnabled: Bool = true

    // MARK: - Live Telemetry & Diagnostics
    let diagnostics = PowerDiagnostics()
    let activity = ActivityMonitor()
    let performance: PerformanceMonitor
    let tasks = AgentTaskStore()
    let notifications: MonitorNotifications
    private(set) var shareMonitoring: Bool
    private(set) var performanceEnabled = false
    private(set) var tasksEnabled = false
    @ObservationIgnored private var lastMonitoringTick: Date?
    var telemetry = SystemTelemetry()
    var recentEvents: [DisplayEvent] = []
    var lastErrorMessage: String? = nil
    var statusNotice: String? = nil

    // MARK: - LAN E2EE Server State
    var listeningPort: UInt16? = nil
    private(set) var fixedPort: UInt16?
    private(set) var relayEnabled = false
    /// The UI receives only route metadata. Credentials stay in Keychain and
    /// the active transport, never in observable view state.
    struct RelayStatus: Identifiable, Equatable {
        let id: UUID
        let endpoint: URL
        let enabled: Bool
        var state: RelayState
    }
    private(set) var relayRoutes: [UUID: [RelayStatus]] = [:]
    private(set) var relayLoadFailures: Set<UUID> = []
    var relayEndpoints: [UUID: URL] { relayRoutes.compactMapValues { $0.first?.endpoint } }
    var relayStates: [UUID: RelayState] {
        var states = relayRoutes.mapValues { routes in
            let values = routes.map(\.state)
            if let failure = values.first(where: { if case .failed = $0 { true } else { false } }) { return failure }
            return [RelayState.connected, .waiting, .connecting, .retrying].first(where: values.contains) ?? .disabled
        }
        for peerID in relayLoadFailures { states[peerID] = .failed(.invalidConfiguration) }
        return states
    }
    private let relayProfiles: RelayProfiles
    let heartbeats: HeartbeatMonitor
    var lanIPAddress: String? = LocalNetworkAddress.primaryLANIPv4()
    var pairedPeers: [PairedPeer] = []
    var connectedPeers: [PairedPeer] = []
    var activePairingPayload: PairingPayload? = nil
    var activePairingURI: String? = nil

    // MARK: - Hardware Metadata
    let hostName: String
    let modelIdentifier: String = MacHardwareInfo.modelIdentifier()
    let osVersion: String = MacHardwareInfo.osVersionString()

    // MARK: - Subsystems
    private let powerAssertions: PowerAssertionManager
    private let virtualDisplayKeeper: VirtualDisplayKeeper
    private let sleepController: SystemSleepController
    private let systemMonitor: any TelemetryMonitoring
    private let defaults: UserDefaults
    private let requestLock: @MainActor () -> Bool
    private let lockTimeout: Duration
    private var recoveringSleep = false
    private var preparingLock = false
    private var stopping = false
    @ObservationIgnored private var pendingLock: Task<Void, Never>?
    private let trustStore: TrustStore
    private(set) var remoteStorageUnavailable: Bool
    private(set) var needsTrustRetry = false
    private let owner: LocalStatus.Owner
    private let loopbackOnly: Bool
    private var lanServer: CaffeinateServer?
    @ObservationIgnored private var serverID: UUID?
    private var countdownTimer: Timer?
    private var isBootstrapped = false
    private var didShutDown = false
    private(set) var previousExitInterrupted = false

    private enum PrefKeys {
        static let keepDisplayAwake = "caffeinate.keepDisplayAwake"
        static let expiresAt = "caffeinate.expiresAt"
        static let timedMode = "caffeinate.timedMode"
        static let awakeMode = "caffeinate.awakeMode"
        static let clamshellStrategy = "caffeinate.clamshellStrategy"
        static let autoRevertOnBattery = "caffeinate.autoRevertOnBattery"
        static let lanServerEnabled = "caffeinate.lanServerEnabled"
        static let checkedRelayDefault = "caffeinate.checkedRelayDefault"
        static let shareMonitoring = "caffeinate.monitoring.share"
    }

    init(defaults: UserDefaults = .standard,
         hostName: String = MacHardwareInfo.hostName(),
         configFile: ConfigFile? = nil,
         storage: any SecureKeyStorage = KeychainStorage(service: "com.caffeinate.mac.trust"),
         owner: LocalStatus.Owner = .application,
         loopbackOnly: Bool = false,
         monitor: any TelemetryMonitoring = SystemMonitor(),
         assertions: PowerAssertionManager = PowerAssertionManager(),
         keeper: VirtualDisplayKeeper = VirtualDisplayKeeper(),
         workDisplays: WorkDisplayManager = WorkDisplayManager(),
         performance: PerformanceMonitor = PerformanceMonitor(),
         notifications: MonitorNotifications? = nil,
         startup: StartupSettings? = nil,
         sleep: SystemSleepController? = nil,
         lockTimeout: Duration = .seconds(4),
         requestLock: @escaping @MainActor () -> Bool = ScreenLocker.lockImmediately) {
        self.defaults = defaults
        self.hostName = hostName
        self.fixedPort = UInt16(exactly: defaults.integer(forKey: "caffeinate.fixedPort")).flatMap { $0 >= 1024 ? $0 : nil }
        let profiles = RelayProfiles(storage: storage)
        self.relayProfiles = profiles
        self.heartbeats = HeartbeatMonitor(profiles: profiles)
        self.layouts = WorkspaceLayouts(defaults: defaults)
        self.startup = startup ?? StartupSettings(defaults: defaults)
        self.performance = performance
        self.notifications = notifications ?? MonitorNotifications(defaults: defaults)
        self.shareMonitoring = defaults.bool(forKey: PrefKeys.shareMonitoring)
        self.workDisplays = workDisplays
        self.configuration = configFile.map(ConfigurationSession.init(file:))
        self.owner = owner
        self.loopbackOnly = loopbackOnly
        let restored = try? TrustStore(validating: storage, defaults: defaults, allowCreation: owner == .application)
        remoteStorageUnavailable = restored == nil
        trustStore = restored ?? TrustStore(storage: InMemorySecureStorage())
        self.systemMonitor = monitor
        self.powerAssertions = assertions
        self.virtualDisplayKeeper = keeper
        self.sleepController = sleep ?? SystemSleepController(defaults: defaults)
        self.requestLock = requestLock
        self.lockTimeout = lockTimeout
        displaySelection = defaults.bool(forKey: PrefKeys.keepDisplayAwake)
        if let rawMode = defaults.string(forKey: PrefKeys.awakeMode),
           let savedMode = AwakeMode(rawValue: rawMode) {
            self.modeSelection = savedMode
        }
        if let rawStrat = defaults.string(forKey: PrefKeys.clamshellStrategy),
           let savedStrat = ClamshellStrategy(rawValue: rawStrat), !savedStrat.usesSystemDisableSleep {
            self.strategySelection = savedStrat
        }
        if defaults.object(forKey: PrefKeys.autoRevertOnBattery) != nil {
            self.batteryPreference = defaults.bool(forKey: PrefKeys.autoRevertOnBattery)
        }
        if defaults.object(forKey: PrefKeys.lanServerEnabled) != nil {
            self.lanServerEnabled = defaults.bool(forKey: PrefKeys.lanServerEnabled)
        }

        if let end = defaults.object(forKey: PrefKeys.expiresAt) as? Date {
            if let mode = defaults.string(forKey: PrefKeys.timedMode).flatMap(AwakeMode.init(rawValue:)) {
                modeSelection = mode
            }
            if end > Date() && modeSelection != .off {
                expiresAt = end
                selectedDuration = .minutes(Int(ceil(end.timeIntervalSinceNow / 60)))
            } else {
                modeSelection = .off
                if configuration == nil { defaults.set(AwakeMode.off.rawValue, forKey: PrefKeys.awakeMode) }
                Self.clearStoredTimer(in: defaults)
            }
        }
        self.pairedPeers = trustStore.allPeers()
        self.needsTrustRetry = trustStore.hasUnsavedRevocations
    }

    // MARK: - Computed Status

    var localFingerprint: String {
        guard !remoteStorageUnavailable, trustStore.hasStoredIdentity else { return String(localized: "Unavailable") }
        return trustStore.localIdentity().fingerprint
    }

    var trustWarning: String? {
        if remoteStorageUnavailable {
            return String(localized: "Can’t access the saved identity or paired devices. Check Keychain access, then reopen Caffeinate. Remote access is paused.")
        }
        if needsTrustRetry {
            return String(localized: "The device is blocked. Retry saving the revocation to Keychain.")
        }
        if owner == .service && lanServerEnabled && !trustStore.hasStoredIdentity {
            return String(localized: "Pair a device in the full dashboard to use remote access.")
        }
        return nil
    }

    var isDisplayAssertionActive: Bool {
        powerAssertions.isDisplayAssertionActive
    }

    var isIdleAssertionActive: Bool {
        powerAssertions.isIdleAssertionActive
    }

    var isVirtualDisplayActive: Bool {
        virtualDisplayKeeper.isActive
    }

    var virtualDisplayState: VirtualDisplayState {
        VirtualDisplayState(mode: awakeMode, strategy: clamshellStrategy,
                            onAC: telemetry.powerSourceKnown ? telemetry.isOnACPower : nil,
                            revertOnBattery: autoRevertOnBattery,
                            locked: telemetry.lockStateKnown ? telemetry.isScreenLocked : nil,
                            active: virtualDisplayKeeper.isActive, connecting: virtualDisplayKeeper.isPreparing,
                            failed: displayError != nil, displays: telemetry.displayListKnown ? telemetry.displays : nil)
    }

    var virtualDisplayStatus: String { virtualDisplayState.displayName }
    var isSystemAssertionActive: Bool { powerAssertions.isSystemAssertionActive }
    var assertionFailed: Bool {
        let requested = policy
        return (requested.preventIdle && !isIdleAssertionActive)
            || (requested.keepDisplayOn && !isDisplayAssertionActive)
            || (requested.preventSystem && !isSystemAssertionActive)
    }

    var sleepStatus: String {
        guard let disabled = telemetry.systemSleepDisabled else { return String(localized: "Unknown") }
        return disabled ? String(localized: "System sleep disabled") : String(localized: "System sleep allowed")
    }

    var displayDropoutCount: Int { systemMonitor.displayDropoutCount }
    var assertionError: String? {
        assertionFailed ? String(localized: "macOS did not grant all keep-awake requests. Check Power and Protection.") : nil
    }

    var sleepError: String? { sleepController.error }
    var recoveryNotice: String? {
        recoveringSleep && sleepError == nil ? String(localized: "Checking whether sleep was restored when Caffeinate last quit.") : nil
    }
    var displayError: String? { virtualDisplayKeeper.error }
    var canRestoreSystemSleep: Bool { sleepController.didEnableSleepDisabledByApp }
    var isChangingSleep: Bool { sleepController.isBusy }
    var isLockPending: Bool { preparingLock }

    var snapshot: MacPowerSnapshot {
        let summary = shareMonitoring ? monitoringSummary : nil
        return MacPowerSnapshot(
            deviceId: trustStore.localIdentity().deviceId,
            hostName: hostName,
            modelIdentifier: modelIdentifier,
            osVersion: osVersion,
            timestamp: Date(),
            awakeMode: awakeMode,
            clamshellStrategy: clamshellStrategy,
            displayAssertionActive: powerAssertions.isDisplayAssertionActive,
            idleAssertionActive: powerAssertions.isIdleAssertionActive,
            virtualDisplayActive: virtualDisplayKeeper.isActive,
            virtualDisplayConnecting: virtualDisplayKeeper.isPreparing,
            virtualDisplayFailed: displayError != nil,
            displayListKnown: telemetry.displayListKnown,
            systemSleepDisabled: telemetry.systemSleepDisabled == true,
            systemSleepStateKnown: telemetry.systemSleepDisabled != nil,
            expiresAt: expiresAt,
            isScreenLocked: telemetry.isScreenLocked,
            lockedSince: telemetry.lockedSince,
            idleSeconds: telemetry.idleSeconds,
            isClamshellClosed: telemetry.isClamshellClosed,
            isOnACPower: telemetry.isOnACPower,
            batteryPercent: telemetry.batteryPercent,
            isCharging: telemetry.isCharging,
            autoRevertOnBattery: autoRevertOnBattery,
            displays: telemetry.displays,
            recentEvents: Array(recentEvents.prefix(25)),
            displayDropoutCount: systemMonitor.displayDropoutCount,
            connectedClientsCount: connectedPeers.count,
            pairedClientsCount: pairedPeers.count,
            workDisplays: workDisplayStatuses, workDisplayRevision: workDisplays.revision,
            monitoring: summary, lockStateKnown: telemetry.lockStateKnown,
            lidStateKnown: telemetry.lidStateKnown, powerSourceKnown: telemetry.powerSourceKnown
        )
    }

    // MARK: - Lifecycle

    func bootstrap(previousExitInterrupted: Bool = false) {
        guard !isBootstrapped, !didShutDown else { return }
        isBootstrapped = true
        self.previousExitInterrupted = previousExitInterrupted
        if previousExitInterrupted {
            statusNotice = String(localized: "The previous session ended unexpectedly. Review power and protection status.")
        }
        activity.onAlert = { [weak self] alert in self?.notifications.post(alert) }
        tasks.onChange = { [weak self] task in self?.activity.recordTask(task) }
        tasks.onProgress = { [weak self] task in self?.activity.recordTask(task, progressOnly: true) }

        if let configuration {
            // A pre-migration timer used to expire to off. Never convert its
            // currently active mode to a permanent request.
            configuration.start(initial: try PowerPreferences.initial(
                mode: expiresAt == nil ? awakeMode : .off, strategy: clamshellStrategy,
                display: keepDisplayAwake, battery: autoRevertOnBattery, lan: lanServerEnabled
            ))
            migrateDefaultRelay(in: configuration)
            if let preferences = configuration.preferences {
                loadPreferences(preferences)
            } else {
                clearTimer()
                modeSelection = .off
                strategySelection = .virtualDisplayOnLock
                displaySelection = false
                batteryPreference = true
                lanServerEnabled = false
            }
            configuration.onReload = { [weak self] previous in self?.applyReload(previous: previous) }
        }

        // Recover a prior interrupted write before allowing another privileged request.
        if sleepController.didEnableSleepDisabledByApp {
            if clamshellStrategy.usesSystemDisableSleep {
                strategySelection = .virtualDisplayOnLock
                defaults.set(clamshellStrategy.rawValue, forKey: PrefKeys.clamshellStrategy)
            }
            recoveringSleep = true
        }
        sleepController.onChange = { [weak self] in
            guard let self, !self.stopping else { return }
            if !self.canRestoreSystemSleep {
                self.recoveringSleep = false
            } else if self.sleepError != nil {
                // Retry clears the error while authorization is pending. Keep
                // the safety interlock until a confirmed restore clears ownership.
                self.recoveringSleep = true
                if self.clamshellStrategy.usesSystemDisableSleep {
                    self.strategySelection = self.configuration?.preferences?.strategy ?? .virtualDisplayOnLock
                }
            }
            self.systemMonitor.refreshNow()
            self.broadcastSnapshot()
        }
        virtualDisplayKeeper.onChange = { [weak self] event in
            guard let self, !self.stopping else { return }
            self.appendEvent(event)
            self.recordDiagnostics()
            // Refresh after this sample has finished. Display enumeration can lag creation.
            Task { @MainActor [weak self] in
                guard let self, !self.stopping else { return }
                self.systemMonitor.refreshNow()
                self.broadcastSnapshot()
            }
        }
        workDisplays.updateProfiles(configuration?.document?.workDisplays ?? [])
        workDisplays.onChange = { [weak self] in
            guard let self, !self.stopping else { return }
            self.appendEvent(DisplayEvent(.displayReconfigured))
            Task { @MainActor [weak self] in
                guard let self, !self.stopping else { return }
                self.systemMonitor.refreshNow()
                self.broadcastSnapshot()
            }
        }
        systemMonitor.virtualDisplayIDs = { [weak self] in
            guard let self else { return [] }
            var ids = self.workDisplays.displayIDs
            if let id = self.virtualDisplayKeeper.activeDisplayID { ids.insert(id) }
            return ids
        }
        systemMonitor.onTelemetryChanged = { [weak self] next in
            guard let self, !self.stopping else { return }
            let previous = self.telemetry
            self.telemetry = next
            self.activity.observeDisplays(next.externalDisplays)
            self.sleepController.observeSystemSleepDisabled(next.systemSleepDisabled)
            if !self.canRestoreSystemSleep { self.recoveringSleep = false }
            self.expireTimerIfNeeded(at: Date())
            if next.lockStateKnown && next.isScreenLocked { self.clearPendingLock() }
            if previous.isOnACPower && !next.isOnACPower && self.autoRevertOnBattery {
                self.appendEvent(DisplayEvent(.safetyRevertTriggered))
            }
            self.reconcile()
            if previous.isScreenLocked && next.lockStateKnown && !next.isScreenLocked &&
                self.clamshellStrategy == .virtualDisplayOnLock {
                self.workDisplays.release(self.workDisplays.mountedIDs)
            }
            self.broadcastSnapshot()
        }
        systemMonitor.onEvent = { [weak self] event in self?.appendEvent(event) }
        systemMonitor.start()

        if lanServerEnabled || relayEnabled { startLANServer() }
        syncRelays()

        syncLocalControl()

        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        countdownTimer = timer
    }

    var needsTerminationCleanup: Bool { isChangingSleep || canRestoreSystemSleep }

    func prepareForTermination() async -> Bool {
        guard !stopping else { return didShutDown }
        stopping = true
        cancelPairingCode()
        clearPendingLock()
        workDisplays.release(workDisplays.mountedIDs)
        virtualDisplayKeeper.reconcile(required: false)
        powerAssertions.releaseAll()
        sleepController.request(false, retry: true)
        await sleepController.waitUntilSettled()
        if sleepController.didEnableSleepDisabledByApp {
            // Keep the failed restore visible. A refresh with the old policy
            // could otherwise queue a new enable while we cancel termination.
            recoveringSleep = false
            restorationFailed = true
            clearTimer()
            modeSelection = .off
            strategySelection = .virtualDisplayOnLock
            // Both the file watcher and telemetry monitor may have advanced
            // their own caches while we waited for administrator approval.
            configuration?.reload()
            stopping = false
            if configuration?.preferences != nil {
                applyReload(previous: nil)
            } else {
                systemMonitor.refreshNow(force: true)
            }
            return false
        }
        return true
    }

    func shutdown() {
        guard !didShutDown else { return }
        didShutDown = true
        stopping = true
        clearPendingLock()
        countdownTimer?.invalidate()
        countdownTimer = nil
        clearTimer()
        configuration?.stop()
        performance.reset()
        tasks.clear()
        activity.forgetTasks()
        activity.onAlert = nil
        notifications.stop()
        controlServer?.stop()
        controlServer = nil
        heartbeats.shutdown()
        stopLANServer()
        systemMonitor.stop()
        workDisplays.onChange = nil
        workDisplays.release(workDisplays.mountedIDs)
        powerAssertions.releaseAll()
        virtualDisplayKeeper.reconcile(required: false)
        sleepController.revertSynchronouslyIfOwned()
    }

    // MARK: - Mode & Protection Controls

    /// Advanced pmset strategies are explicit choices for this running
    /// session only. No imported version-1 configuration can request one.
    private func loadPreferences(_ preferences: PowerPreferences) {
        // A file edit must not resume wake requests after a failed quit.
        if expiresAt == nil && !restorationFailed { modeSelection = preferences.mode }
        strategySelection = preferences.strategy
        displaySelection = preferences.display
        batteryPreference = preferences.battery
        lanServerEnabled = preferences.lan
        relayEnabled = preferences.relay
        applyMonitoring(preferences)
    }

    private func applyReload(previous: PowerPreferences?) {
        guard !stopping, let preferences = configuration?.preferences else { return }
        workDisplays.updateProfiles(configuration?.document?.workDisplays ?? [])
        let previousLAN = lanServerEnabled
        let previousRelay = relayEnabled
        let activeStrategy = strategySelection
        loadPreferences(preferences)
        // A formatting, CLI, or display-brightness edit alone must not start
        // an administrator prompt to undo an otherwise unchanged session.
        if activeStrategy.usesSystemDisableSleep, previous?.mode == preferences.mode,
           previous?.battery == preferences.battery, previous?.strategy == preferences.strategy {
            strategySelection = activeStrategy
        }
        if previousLAN != lanServerEnabled {
            updateListener()
        }
        if previousRelay != relayEnabled {
            defaults.set(true, forKey: PrefKeys.checkedRelayDefault)
            syncRelays()
        }
        syncLocalControl()
        systemMonitor.refreshNow(force: true)
    }

    @discardableResult
    func setAwakeMode(_ mode: AwakeMode, duration: AwakeDuration? = nil, strategy: ClamshellStrategy? = nil) -> Bool {
        guard !stopping else { return false }
        guard mode == .off || !restorationFailed || !canRestoreSystemSleep else { return false }
        guard strategy?.usesSystemDisableSleep != true || !mustFinishRecovery else { return false }
        if case .minutes(let minutes) = duration, !ControlRequest.validMinutes(minutes) { return false }
        let timed = mode != .off && (duration?.timeInterval != nil || (duration == nil && expiresAt != nil))
        var changes = timed ? [:] : PowerPreferences.modeChanges(mode)
        if let strategy, !strategy.usesSystemDisableSleep && !timed {
            changes["clamshell.strategy"] = strategy.rawValue
        }
        let saved = changes.isEmpty || (configuration?.save(changes) ?? true)
        // A conflict must never prevent releasing resources on the user's Mac.
        guard saved || mode == .off || (mode == .standard && awakeMode == .clamshellShield) else { return false }
        lastErrorMessage = nil
        statusNotice = nil
        if !timed { automation.override(.mode) }
        if strategy != nil && !timed { automation.override(.strategy) }
        if !canRestoreSystemSleep { restorationFailed = false }
        modeSelection = mode
        if let strategy { strategySelection = strategy }
        if configuration == nil {
            defaults.set(mode.rawValue, forKey: PrefKeys.awakeMode)
            if let strategy, !strategy.usesSystemDisableSleep {
                defaults.set(strategy.rawValue, forKey: PrefKeys.clamshellStrategy)
            }
        }
        if mode != .clamshellShield, clamshellStrategy.usesSystemDisableSleep {
            strategySelection = configuration?.preferences?.strategy ?? .virtualDisplayOnLock
        }
        if timed {
            if let duration, let seconds = duration.timeInterval {
                selectedDuration = duration
                expiresAt = Date().addingTimeInterval(seconds)
            }
            defaults.set(mode.rawValue, forKey: PrefKeys.timedMode)
            defaults.set(expiresAt, forKey: PrefKeys.expiresAt)
        } else {
            clearTimer()
        }
        reconcile()
        broadcastSnapshot()
        return saved
    }

    private func clearTimer() {
        expiresAt = nil
        selectedDuration = .indefinite
        Self.clearStoredTimer(in: defaults)
    }

    static func clearStoredTimer(in defaults: UserDefaults) {
        defaults.removeObject(forKey: PrefKeys.expiresAt)
        defaults.removeObject(forKey: PrefKeys.timedMode)
    }

    func cancelTimer() {
        guard !stopping, expiresAt != nil else { return }
        resetTimedMode()
        systemMonitor.refreshNow(force: true)
    }

    private func expireTimerIfNeeded(at now: Date) {
        guard let deadline = expiresAt, now >= deadline else { return }
        resetTimedMode()
        statusNotice = String(localized: "Keep-awake timer ended")
    }

    private func resetTimedMode() {
        clearTimer()
        if let preferences = configuration?.preferences {
            modeSelection = preferences.mode
            strategySelection = preferences.strategy
        } else {
            modeSelection = .off
            if configuration == nil { defaults.set(AwakeMode.off.rawValue, forKey: PrefKeys.awakeMode) }
        }
    }

    private var mustFinishRecovery: Bool {
        recoveringSleep || (restorationFailed && canRestoreSystemSleep)
    }

    func setClamshellStrategy(_ strategy: ClamshellStrategy) {
        guard !stopping, !strategy.usesSystemDisableSleep || !mustFinishRecovery else { return }
        if let configuration, !strategy.usesSystemDisableSleep {
            guard configuration.save(["clamshell.strategy": strategy.rawValue]) || clamshellStrategy.usesSystemDisableSleep else { return }
        }
        automation.override(.strategy)
        strategySelection = strategy
        if configuration == nil && !strategy.usesSystemDisableSleep {
            defaults.set(strategy.rawValue, forKey: PrefKeys.clamshellStrategy)
        }
        reconcile()
        broadcastSnapshot()
    }

    @discardableResult
    func setDuration(_ duration: AwakeDuration) -> Bool {
        if awakeMode == .off, let preferences = configuration?.preferences {
            return setAwakeMode(preferences.clamshellEnabled ? .clamshellShield : .standard,
                                duration: duration, strategy: preferences.strategy)
        } else {
            return setAwakeMode(awakeMode == .off ? .clamshellShield : awakeMode, duration: duration)
        }
    }

    @discardableResult
    func setAutoRevertOnBattery(_ enabled: Bool) -> Bool {
        guard !stopping, enabled || !clamshellStrategy.usesSystemDisableSleep else { return false }
        let saved = configuration?.save(["power.autoRevertOnBattery": String(enabled)]) ?? true
        guard saved || enabled else { return false }
        batteryPreference = enabled
        if configuration == nil { defaults.set(enabled, forKey: PrefKeys.autoRevertOnBattery) }
        reconcile()
        broadcastSnapshot()
        return saved
    }

    func setKeepDisplayAwake(_ enabled: Bool) {
        guard !stopping, (configuration?.save(["power.keepDisplayAwake": String(enabled)]) ?? true) || !enabled else { return }
        automation.override(.keepDisplayAwake)
        displaySelection = enabled
        if configuration == nil { defaults.set(enabled, forKey: PrefKeys.keepDisplayAwake) }
        reconcile()
        broadcastSnapshot()
    }

    func setCLIEnabled(_ enabled: Bool) {
        guard !stopping, configuration?.save(["interfaces.cli": String(enabled)]) == true else { return }
        syncLocalControl()
    }

    func setMCPEnabled(_ enabled: Bool) {
        guard !stopping else { return }
        _ = configuration?.save(["interfaces.mcp": String(enabled)])
    }

    func saveAutomationRules(_ rules: [AutomationRule], expectedRevision: String) throws {
        guard !stopping, let configuration else { throw ConfigFileError.unavailable }
        try configuration.saveRules(rules, expectedRevision: expectedRevision)
    }

    func retryDisplay() {
        guard !stopping else { return }
        virtualDisplayKeeper.retry()
        broadcastSnapshot()
    }

    func retrySleepChange() {
        guard !stopping else { return }
        sleepController.request(!mustFinishRecovery && policy.disableSleep, retry: true)
        recordDiagnostics()
    }

    func restoreSystemSleep() {
        guard !stopping else { return }
        if clamshellStrategy.usesSystemDisableSleep {
            setClamshellStrategy(.virtualDisplayOnLock)
        }
        sleepController.request(false, retry: true)
    }

    @discardableResult
    func lockScreen(triggeredBy remotePeerName: String? = nil) -> Bool {
        guard !stopping else { return false }
        systemMonitor.refreshNow()
        if (telemetry.lockStateKnown && telemetry.isScreenLocked) || preparingLock { return true }
        preparingLock = true
        reconcile()
        recordDiagnostics()
        guard requestLock() else {
            clearPendingLock()
            reconcile()
            lastErrorMessage = String(localized: "Unable to lock the screen. Lock your Mac manually.")
            broadcastSnapshot()
            return false
        }
        if let remotePeerName {
            appendEvent(DisplayEvent(.remoteCommandExecuted, context: .init(peerName: remotePeerName)))
        }
        pendingLock = Task { @MainActor [weak self, lockTimeout] in
            do { try await Task.sleep(for: lockTimeout) } catch { return }
            guard let self, self.preparingLock, !self.stopping else { return }
            self.systemMonitor.refreshNow()
            guard self.preparingLock else { return }
            self.clearPendingLock()
            self.lastErrorMessage = String(localized: "Lock not confirmed. Check your Mac.")
            self.reconcile()
            self.broadcastSnapshot()
        }
        systemMonitor.refreshNow()
        broadcastSnapshot()
        return true
    }

    private func clearPendingLock() {
        pendingLock?.cancel()
        pendingLock = nil
        preparingLock = false
    }

    // MARK: - LAN E2EE Server & Pairing

    func setLANServerEnabled(_ enabled: Bool) {
        guard !stopping else { return }
        guard (configuration?.save(["network.lan.enabled": String(enabled)]) ?? true) || !enabled else { return }
        lanServerEnabled = enabled
        if configuration == nil { defaults.set(enabled, forKey: PrefKeys.lanServerEnabled) }
        updateListener()
    }

    private func updateListener() {
        cancelPairingCode()
        listeningPort = nil
        if lanServerEnabled {
            if lanServer == nil { startLANServer() }
            else { startListener() }
        } else if relayEnabled {
            lanServer?.stopListening()
        } else { stopLANServer() }
    }

    func setFixedPort(_ port: UInt16?) {
        guard !stopping, port == nil || (port ?? 0) >= 1024 else { return }
        fixedPort = port
        defaults.set(Int(port ?? 0), forKey: "caffeinate.fixedPort")
        if lanServerEnabled { updateListener() }
    }

    func generatePairingCode() {
        guard owner == .application, !remoteStorageUnavailable else { return }
        if !lanServerEnabled || lanServer == nil {
            setLANServerEnabled(true)
        }
        guard lanServerEnabled, let server = lanServer else { return }
        lanIPAddress = LocalNetworkAddress.primaryLANIPv4()
        let payload = server.beginPairingSession(ttl: 300)
        activePairingPayload = payload
        activePairingURI = try? payload.toURIString()
    }

    func cancelPairingCode() {
        lanServer?.cancelPairingSession()
        activePairingPayload = nil
        activePairingURI = nil
    }

    func revokePairedPeer(_ peer: PairedPeer) {
        if let lanServer {
            lanServer.revokePeer(id: peer.id)
        } else {
            trustStore.removePeer(id: peer.id)
        }
        forgetRelay(peer.id)
        needsTrustRetry = trustStore.hasUnsavedRevocations
        pairedPeers = trustStore.allPeers()
        broadcastSnapshot()
    }

    func retryRevocations() {
        guard !stopping, needsTrustRetry else { return }
        needsTrustRetry = !trustStore.retryRevocations()
    }

    // MARK: - Private Helpers

    private func stopLANServer() {
        serverID = nil
        lanServer?.stop()
        lanServer = nil
        listeningPort = nil
        connectedPeers = []
        activePairingPayload = nil
        activePairingURI = nil
    }

    private func startLANServer() {
        guard !stopping, !remoteStorageUnavailable, lanServer == nil,
              owner == .application || trustStore.hasStoredIdentity else { return }
        do { try trustStore.prepareIdentity() }
        catch {
            remoteStorageUnavailable = true
            return
        }
        let id = UUID()
        serverID = id
        lanIPAddress = LocalNetworkAddress.primaryLANIPv4()

        let server = CaffeinateServer(
            serverName: hostName,
            trustStore: trustStore,
            port: nil,
            advertiseBonjour: true,
            snapshotProvider: { [weak self] in
                await MainActor.run {
                    guard let self, self.serverID == id else { return Self.fallbackSnapshot() }
                    return self.snapshot
                }
            },
            commandHandler: { [weak self] command, peer in
                guard let self else {
                    return (false, String(localized: "Mac status unavailable"), await Self.fallbackSnapshot())
                }
                return await self.handleRemoteCommand(command, from: peer, serverID: id)
            },
            callbacks: CaffeinateServerCallbacks(
                onListeningPortChanged: { [weak self] port in
                    Task { @MainActor [weak self] in
                        guard let self, self.serverID == id else { return }
                        self.listeningPort = self.lanServerEnabled ? port : nil
                        self.lanIPAddress = LocalNetworkAddress.primaryLANIPv4()
                    }
                },
                onConnectedPeersChanged: { [weak self] peers in
                    Task { @MainActor [weak self] in
                        guard let self, self.serverID == id else { return }
                        self.connectedPeers = peers
                        self.pairedPeers = self.trustStore.allPeers()
                    }
                },
                onPeerPaired: { [weak self] peer in
                    Task { @MainActor [weak self] in
                        guard let self, self.serverID == id,
                              self.trustStore.peer(id: peer.id)?.identityPublicKey == peer.identityPublicKey else { return }
                        self.pairedPeers = self.trustStore.allPeers()
                        self.activePairingPayload = nil
                        self.activePairingURI = nil
                        self.statusNotice = String(localized: "Securely paired with \(peer.name)")
                        self.appendEvent(DisplayEvent(.remoteCommandExecuted, context: .init(
                            peerName: peer.name, fingerprint: peer.fingerprint
                        )))
                    }
                },
                onServerError: { [weak self] msg in
                    Task { @MainActor [weak self] in
                        guard let self, self.serverID == id else { return }
                        self.lastErrorMessage = msg
                    }
                },
                onRelayRouteStateChanged: { [weak self] peerID, routeID, state in
                    Task { @MainActor [weak self] in
                        guard let self, self.serverID == id, self.relayEnabled, state != .disabled,
                              let index = self.relayRoutes[peerID]?.firstIndex(where: { $0.id == routeID && $0.enabled })
                        else { return }
                        self.relayRoutes[peerID]?[index].state = state
                    }
                },
                hostedRelay: { [weak self] peer in
                    await self?.automaticRelay(for: peer, serverID: id)
                }
            )
        )
        lanServer = server
        if lanServerEnabled { startListener() }
    }

    private func startListener() {
        lanServer?.stopListening()
        do {
            try lanServer?.start(portOverride: fixedPort, loopbackOnly: loopbackOnly)
            lastErrorMessage = nil
        } catch {
            self.lastErrorMessage = String(localized: "Couldn’t start the encrypted local network service. \(error.localizedDescription)")
        }
    }

    private func handleRemoteCommand(
        _ command: RemoteCommand,
        from peer: PairedPeer,
        serverID: UUID
    ) -> (ok: Bool, message: String?, snapshot: MacPowerSnapshot) {
        // A command may have been enqueued just before a user revoked the
        // phone or disabled its route. Recheck at the point of execution.
        guard !Task.isCancelled, self.serverID == serverID,
              trustStore.peer(id: peer.id)?.identityPublicKey == peer.identityPublicKey else {
            return (false, nil, Self.fallbackSnapshot())
        }
        guard !stopping else { return (false, String(localized: "Caffeinate is quitting"), snapshot) }
        switch command {
        case .getStatus:
            systemMonitor.refreshNow()
            workDisplays.refresh()
            return (true, nil, snapshot)

        case .setAwake(let mode, let duration, let strategy):
            // Only the local dashboard may initiate an administrator action.
            if mode == .clamshellShield && (strategy ?? clamshellStrategy).usesSystemDisableSleep &&
                (strategy != nil || awakeMode != .clamshellShield) {
                return (false, String(localized: "Administrator strategies require the full dashboard."), snapshot)
            }
            guard setAwakeMode(mode, duration: duration, strategy: strategy) else { return (false, nil, snapshot) }
            appendEvent(DisplayEvent(.remoteCommandExecuted, context: .init(peerName: peer.name, mode: mode)))
            return (true, String(localized: "Switched to \(mode.displayName)"), snapshot)

        case .lockScreen:
            let accepted = lockScreen(triggeredBy: peer.name)
            let message = telemetry.lockStateKnown && telemetry.isScreenLocked ? String(localized: "Mac locked") : String(localized: "Lock requested. Waiting for confirmation…")
            return (accepted, accepted ? message : String(localized: "Couldn’t send the lock request"), snapshot)

        case .setAutoRevertOnBattery(let enabled):
            guard setAutoRevertOnBattery(enabled) else { return (false, nil, snapshot) }
            return (true, enabled ? String(localized: "Battery protection enabled") : String(localized: "Battery protection disabled"), snapshot)

        case .setWorkDisplay(let id, let mounted, let revision):
            do {
                try changeWorkDisplay(id: id, mounted: mounted, revision: revision)
                appendEvent(DisplayEvent(.remoteCommandExecuted, context: .init(peerName: peer.name)))
                return (true, nil, snapshot)
            } catch {
                return (false, error.localizedDescription, snapshot)
            }

        case .ping:
            return (true, nil, snapshot)
        }
    }

    private var policy: PowerPolicy {
        PowerPolicy(mode: awakeMode, strategy: clamshellStrategy, keepDisplayAwake: keepDisplayAwake,
                    autoRevertOnBattery: autoRevertOnBattery, onAC: telemetry.powerSourceKnown && telemetry.isOnACPower,
                    locked: telemetry.isScreenLocked, preparingLock: preparingLock)
    }

    private func reconcile() {
        guard !stopping else { return }
        var nextRules = automation
        nextRules.evaluate(automationRules, on: telemetry, timed: expiresAt != nil,
                           advanced: strategySelection.usesSystemDisableSleep, paused: restorationFailed)
        // Automation cannot turn a previously selected administrator strategy
        // into an authorization request when the mode changes.
        if strategySelection.usesSystemDisableSleep, let mode = nextRules.mode, mode != modeSelection {
            strategySelection = configuration?.preferences?.strategy ?? .virtualDisplayOnLock
            nextRules.evaluate(automationRules, on: telemetry, timed: expiresAt != nil,
                               advanced: false, paused: restorationFailed)
        }
        if automation != nextRules {
            automation = nextRules
            activity.recordRules(nextRules.sources)
        }
        let next = policy
        if ((!telemetry.powerSourceKnown || !telemetry.isOnACPower) && autoRevertOnBattery) ||
            (lastPolicyMode != nil && lastPolicyMode != awakeMode && awakeMode != .clamshellShield) {
            workDisplays.release(workDisplays.mountedIDs)
        }
        lastPolicyMode = awakeMode
        workDisplays.refresh()
        powerAssertions.apply(next)
        virtualDisplayKeeper.reconcile(required: next.mountVirtual)
        sleepController.request(!mustFinishRecovery && next.disableSleep)
    }

    func handleTick(now: Date = Date()) {
        guard !stopping else { return }
        if needsTrustRetry && !trustStore.hasUnsavedRevocations { needsTrustRetry = false }
        workDisplays.refresh()
        if let exp = expiresAt, now >= exp {
            expireTimerIfNeeded(at: now)
            systemMonitor.refreshNow(force: true)
        }
        if let pairing = activePairingPayload, pairing.isExpired {
            cancelPairingCode()
        }
        let due = lastMonitoringTick.map { now.timeIntervalSince($0) } ?? 2
        let refresh = due >= 1.9 || due < 0
        if refresh {
            lastMonitoringTick = now
            if performanceEnabled { performance.sample(now: now) }
        }
        if tasksEnabled { tasks.expire(now: now) }
        recordDiagnostics()
        if refresh && shareMonitoring && !connectedPeers.isEmpty { lanServer?.broadcastStatus(snapshot) }
    }

    func workspaceSignal(_ signal: PowerDiagnostics.Signal) {
        guard !stopping else { return }
        activity.record(signal)
        if signal == .systemDidWake || signal == .systemWillSleep {
            performance.reset()
            lastMonitoringTick = nil
        }
        if signal == .systemDidWake {
            // Expire a timer against the new power/lock sample before the
            // first decision. Unchanged samples must also end expired timers.
            systemMonitor.refreshNow(force: true)
            handleTick()
        }
        recordDiagnostics(signal)
    }

    private func recordDiagnostics(_ signal: PowerDiagnostics.Signal = .sample) {
        guard !stopping else { return }
        let state = PowerDiagnostics.State(
            mode: awakeMode, strategy: clamshellStrategy, onAC: telemetry.isOnACPower,
            batteryProtection: autoRevertOnBattery, lidClosed: telemetry.isClamshellClosed,
            locked: telemetry.isScreenLocked, lockPending: preparingLock,
            externalDisplayCount: telemetry.externalDisplays?.count,
            builtInDisplayCount: telemetry.displayListKnown ? telemetry.displays.filter(\.isBuiltin).count : nil,
            workDisplayCount: workDisplays.onlineCount, displayInterruptions: activity.interruptions,
            missingExternalDisplays: activity.missingCount,
            externalDisconnects: systemMonitor.displayDropoutCount, virtualDisplay: virtualDisplayState,
            idleAssertion: isIdleAssertionActive, displayAssertion: isDisplayAssertionActive,
            acSystemAssertion: isSystemAssertionActive, displayRequested: policy.keepDisplayOn,
            systemSleepDisabled: telemetry.systemSleepDisabled, sleepChangeInProgress: isChangingSleep,
            sleepChangeFailed: sleepError != nil, sleepRecoveryMarker: canRestoreSystemSleep
        )
        let gaps = diagnostics.observationGaps
        diagnostics.record(state, signal: signal)
        if diagnostics.observationGaps != gaps, let ms = diagnostics.entries.last?.observationGapMilliseconds {
            activity.recordGap(ms)
        }
        activity.reconcile(tasks: tasks.records, failedSleep: sleepError != nil,
                           failedShield: displayError != nil, failedAssertion: assertionFailed)
    }

    private func appendEvent(_ event: DisplayEvent) {
        activity.record(event)
        recentEvents.insert(event, at: 0)
        if recentEvents.count > 60 {
            recentEvents.removeLast(recentEvents.count - 60)
        }
    }

    private func broadcastSnapshot() {
        recordDiagnostics()
        lanServer?.broadcastStatus(snapshot)
    }

    private static func fallbackSnapshot() -> MacPowerSnapshot {
        MacPowerSnapshot(
            deviceId: UUID(),
            hostName: MacHardwareInfo.hostName(),
            modelIdentifier: MacHardwareInfo.modelIdentifier(),
            osVersion: MacHardwareInfo.osVersionString(),
            awakeMode: .off,
            clamshellStrategy: .virtualDisplayOnLock,
            displayAssertionActive: false,
            idleAssertionActive: false,
            virtualDisplayActive: false, displayListKnown: false,
            systemSleepDisabled: false, systemSleepStateKnown: false,
            expiresAt: nil,
            isScreenLocked: false,
            lockedSince: nil,
            idleSeconds: 0,
            isClamshellClosed: false,
            isOnACPower: true,
            batteryPercent: nil,
            isCharging: false,
            autoRevertOnBattery: true,
            displays: [],
            recentEvents: [],
            displayDropoutCount: 0,
            connectedClientsCount: 0,
            pairedClientsCount: 0, lockStateKnown: false, lidStateKnown: false, powerSourceKnown: false
        )
    }
}

// MARK: - Local CLI
extension AppState {
    private func syncLocalControl() {
        cliProblem = nil
        guard let configuration, configuration.preferences?.cli == true else {
            controlServer?.stop()
            controlServer = nil
            return
        }
        guard controlServer == nil else { return }
        let server = LocalControlServer(configURL: configuration.file.url) { [weak self] data in
            guard let self, let command = try? JSONDecoder().decode(ControlRequest.self, from: data) else {
                return ControlReply(ok: false, result: "invalidRequest").encoded()
            }
            return self.handleLocalCommand(command).encoded()
        }
        do {
            try server.start()
            controlServer = server
        } catch {
            cliProblem = String(localized: "Local commands are unavailable. Check for another running copy of Caffeinate.")
        }
    }

    private func handleLocalCommand(_ request: ControlRequest) -> ControlReply {
        guard !stopping, let configuration, configuration.preferences?.cli == true else {
            return ControlReply(ok: false, result: "unavailable")
        }
        guard request.action == .awake || request.minutes == nil,
              request.action.changesDisplay || (request.profileID == nil && request.displayRevision == nil),
              request.action == .taskReport || request.report == nil,
              request.action == .taskRemove || (request.taskID == nil && request.taskSource == nil),
              request.fromMCP != true || (!request.action.changesDisplay && request.action != .displays && !request.action.monitoring) else {
            return ControlReply(ok: false, result: "invalidRequest")
        }
        // Account for edits that arrived during the watcher's debounce window.
        if request.fromMCP == true || request.action == .reload || request.action == .lock ||
            request.action == .awake || request.action == .cancel ||
            request.action == .displays || request.action.changesDisplay || request.action.monitoring {
            guard configuration.reload() else {
                return ControlReply(ok: false, result: "invalidConfiguration", status: localStatus())
            }
            if request.fromMCP == true && configuration.preferences?.mcp != true {
                return ControlReply(ok: false, result: "disabled")
            }
            if request.action != .reload && configuration.preferences?.cli != true {
                return ControlReply(ok: false, result: "disabled")
            }
        }
        var outcome = "current"
        switch request.action {
        case .monitor:
            systemMonitor.refreshNow()
            tasks.expire()
            recordDiagnostics()
            return ControlReply(ok: true, result: "current", monitoring: monitoringSummary)
        case .taskReport, .taskRemove, .taskList:
            guard tasksEnabled else { return ControlReply(ok: false, result: "tasksDisabled") }
            do {
                if request.action == .taskReport {
                    guard let report = request.report else { return ControlReply(ok: false, result: "invalidRequest") }
                    let task = try tasks.submit(report)
                    monitoringChanged()
                    return ControlReply(ok: true, result: "reported", tasks: [task])
                }
                if request.action == .taskRemove {
                    guard let source = request.taskSource, let id = request.taskID else {
                        return ControlReply(ok: false, result: "invalidRequest")
                    }
                    try removeTask(source: source, id: id)
                    outcome = "removed"
                }
                tasks.expire()
                recordDiagnostics()
                return ControlReply(ok: true, result: outcome, tasks: tasks.records)
            } catch {
                let reason = switch error as? AgentTaskError {
                case .capacity: "taskCapacity"
                case .notFound: "taskNotFound"
                default: "invalidRequest"
                }
                return ControlReply(ok: false, result: reason)
            }
        case .displays, .mountDisplay, .unmountDisplay:
            systemMonitor.refreshNow()
            workDisplays.refresh()
            if request.action.changesDisplay {
                guard let id = request.profileID, let revision = request.displayRevision else {
                    return ControlReply(ok: false, result: "invalidRequest")
                }
                do {
                    try changeWorkDisplay(id: id, mounted: request.action == .mountDisplay, revision: revision)
                    outcome = workDisplays.state(of: id).rawValue
                } catch {
                    let reason = switch error as? WorkDisplayError {
                    case .lastDisplay: "reviewOnMac"
                    case .creationFailed: "displayFailed"
                    default: "displayUnavailable"
                    }
                    return ControlReply(ok: false, result: reason, workDisplays: workDisplayStatuses,
                                        workDisplayRevision: workDisplays.revision)
                }
            }
            return ControlReply(ok: true, result: outcome, workDisplays: workDisplayStatuses,
                                workDisplayRevision: workDisplays.revision)
        case .status, .explain:
            systemMonitor.refreshNow()
        case .reload:
            outcome = "reloaded"
        case .awake:
            guard let minutes = request.minutes, ControlRequest.validMinutes(minutes) else {
                return ControlReply(ok: false, result: "invalidDuration")
            }
            guard setDuration(.minutes(minutes)) else {
                return ControlReply(ok: false, result: "unavailable", status: localStatus())
            }
            outcome = "timerStarted"
        case .cancel:
            outcome = expiresAt == nil ? "noTimer" : "timerCancelled"
            cancelTimer()
        case .lock:
            guard lockScreen() else { return ControlReply(ok: false, result: "lockFailed", status: localStatus()) }
            outcome = telemetry.lockStateKnown && telemetry.isScreenLocked ? "locked" : "lockPending"
        }
        var status = localStatus()
        if request.action == .explain {
            status.explanation = [
                "mode": status.source,
                "strategy": ruleSources["strategy"] != nil ? "rule" : (clamshellStrategy.usesSystemDisableSleep ? "session" : "configuration"),
                "keepDisplayAwake": ruleSources["keepDisplayAwake"] != nil ? "rule" : "configuration",
                "power": telemetry.powerSourceKnown ? (telemetry.isOnACPower ? "ac" : "battery") : "unknown",
                "priority": !telemetry.isOnACPower && autoRevertOnBattery ? "batteryProtection" : status.source
            ]
        }
        return ControlReply(ok: true, result: outcome, status: status)
    }

    func localStatus() -> LocalStatus {
        let requested = policy
        let shield = awakeMode == .clamshellShield
        let source = ruleSources["mode"] != nil ? "rule" :
            (expiresAt != nil ? "timer" : (configuration?.preferences?.mode == awakeMode ? "configuration" : "session"))
        let protection = !shield ? "shieldOff" :
            (!telemetry.isOnACPower && autoRevertOnBattery ? "batteryProtection" : "strategy")
        let virtualReason = protection != "strategy" ? protection :
            (virtualDisplayState == .standby ? "waitingForLock" : "strategy")
        return LocalStatus(
            observedAt: Date(), revision: configuration?.revision, configurationValid: configuration?.problem == nil,
            configurationStale: configuration?.revision != (try? configuration?.file.currentRevision()),
            source: source, mode: awakeMode, configuredMode: configuration?.preferences?.mode,
            strategy: clamshellStrategy, expiresAt: expiresAt,
            locked: telemetry.lockStateKnown ? telemetry.isScreenLocked : nil, lockPending: isLockPending,
            acPower: telemetry.powerSourceKnown ? telemetry.isOnACPower : nil,
            lidClosed: telemetry.lidStateKnown ? telemetry.isClamshellClosed : nil,
            externalDisplays: telemetry.externalDisplays?.count,
            virtualDisplay: virtualDisplayState.rawValue, systemSleepDisabled: telemetry.systemSleepDisabled,
            sleepChangePending: isChangingSleep, sleepChangeFailed: sleepError != nil,
            resources: [
                "idle": .init(requested: requested.preventIdle, active: isIdleAssertionActive, reason: source),
                "display": .init(requested: requested.keepDisplayOn, active: isDisplayAssertionActive,
                                 reason: awakeMode == .off ? "modeOff" : "keepDisplayAwake"),
                "system": .init(requested: requested.preventSystem, active: isSystemAssertionActive,
                                reason: telemetry.isOnACPower ? source : "requiresAC"),
                "virtualDisplay": .init(requested: requested.mountVirtual, active: isVirtualDisplayActive,
                                        reason: virtualReason),
                "sleepDisabled": .init(requested: requested.disableSleep, active: telemetry.systemSleepDisabled,
                                       reason: protection)
            ],
            owner: owner, trustUnavailable: remoteStorageUnavailable, revocationPending: needsTrustRetry,
            previousExitInterrupted: previousExitInterrupted, sleepRestorePending: mustFinishRecovery ||
                (canRestoreSystemSleep && !requested.disableSleep),
            matchedRuleIDs: matchedRuleIDs, ruleSources: ruleSources
        )
    }
}

// MARK: - Work displays

enum WorkDisplayError: LocalizedError, Equatable {
    case lastDisplay, unavailable, creationFailed, keeperUnavailable, arrangementFailed

    var errorDescription: String? {
        switch self {
        case .arrangementFailed: String(localized: "macOS did not accept this arrangement. Review Displays in System Settings.")
        case .lastDisplay: String(localized: "This may be the last display. Your Mac could sleep and disconnect. Review on the Mac.")
        case .unavailable: String(localized: "Display settings changed or this action is unavailable. Refresh and try again.")
        case .creationFailed: String(localized: "macOS could not create this display. Try a different mode.")
        case .keeperUnavailable: String(localized: "Keep-alive display not confirmed. The work displays were left connected.")
        }
    }
}

extension AppState {
    var keeperID: UInt32? { virtualDisplayKeeper.isActive ? virtualDisplayKeeper.activeDisplayID : nil }

    func screenName(_ screen: DisplayInfo) -> String {
        if let profile = workDisplays.profile(forDisplayID: screen.id) { return profile.name }
        if screen.id == keeperID { return String(localized: "Keep-alive Display") }
        return screen.displayName
    }

    var workDisplaysAllowed: Bool {
        !stopping && !restorationFailed && ((telemetry.powerSourceKnown && telemetry.isOnACPower) || !autoRevertOnBattery)
    }

    var workDisplayStatuses: [WorkDisplayStatus] {
        workDisplays.statuses(sample: telemetry, keeperID: keeperID,
                              allowMount: workDisplaysAllowed,
                              allowChanges: !stopping && configuration?.problem == nil && configuration?.revision != nil)
    }

    func saveWorkDisplays(_ profiles: [WorkDisplayProfile], revision: String) throws {
        guard !stopping, let configuration else { throw ConfigFileError.unavailable }
        try configuration.saveWorkDisplays(profiles, expectedRevision: revision)
    }

    /// Called on the main actor from GUI, an authenticated peer or the same-user socket.
    /// An ID is meaningful only for the generation the caller actually saw.
    func changeWorkDisplay(id: UUID, mounted: Bool, revision: UUID) throws {
        guard !stopping else { throw WorkDisplayError.unavailable }
        systemMonitor.refreshNow()
        workDisplays.refresh()
        guard workDisplays.revision == revision, let configuration, configuration.problem == nil,
              let accepted = configuration.revision,
              (try? configuration.file.currentRevision()) == accepted else { throw WorkDisplayError.unavailable }
        if mounted {
            guard workDisplaysAllowed && workDisplays.canMount(id) else { throw WorkDisplayError.unavailable }
            guard workDisplays.mount(id) else { throw WorkDisplayError.creationFailed }
        } else {
            guard workDisplays.state(of: id) == .online else { throw WorkDisplayError.unavailable }
            try removeWorkDisplays([id], revision: revision)
        }
    }

    func arrangeWorkDisplay(_ id: UUID, placement: WorkDisplayProfile.Placement, revision: UUID) throws {
        guard !stopping else { throw WorkDisplayError.unavailable }
        systemMonitor.refreshNow()
        guard workDisplaysAllowed else { throw WorkDisplayError.unavailable }
        try workDisplays.arrange(id, as: placement, revision: revision)
    }

    /// Only the Mac confirmation dialog may explicitly allow a risky removal.
    func removeWorkDisplays(_ ids: Set<UUID>, revision: UUID, confirmed: Bool = false) throws {
        guard !stopping else { throw WorkDisplayError.unavailable }
        systemMonitor.refreshNow()
        // Recheck all alternative screens even when the telemetry sample is
        // identical to the last one and the monitor emitted no callback.
        reconcile()
        guard workDisplays.revision == revision, !ids.isEmpty, ids.isSubset(of: workDisplays.mountedIDs) else {
            throw WorkDisplayError.unavailable
        }
        guard confirmed || !workDisplays.needsRemovalWarning(ids, sample: telemetry, keeperID: keeperID) else {
            throw WorkDisplayError.lastDisplay
        }
        workDisplays.release(ids)
    }

    var canSwitchToAlwaysOn: Bool {
        workDisplaysAllowed && expiresAt == nil && !clamshellStrategy.usesSystemDisableSleep &&
            configuration?.problem == nil && configuration?.revision != nil
    }

    /// This is an explicit local choice. Wait for both online verification and
    /// the current screen list before releasing anything. Never queue a later removal.
    func protectAndRemoveWorkDisplays(_ ids: Set<UUID>, revision: UUID) async throws {
        guard canSwitchToAlwaysOn, workDisplays.revision == revision, !ids.isEmpty,
              ids.isSubset(of: workDisplays.mountedIDs),
              setAwakeMode(.clamshellShield, duration: .indefinite, strategy: .virtualDisplayAlways)
        else { throw WorkDisplayError.keeperUnavailable }
        for _ in 0..<40 {
            try Task.checkCancellation()
            guard !stopping, displayError == nil, workDisplays.revision == revision else { break }
            systemMonitor.refreshNow()
            reconcile()
            if let keeperID, clamshellStrategy == .virtualDisplayAlways, telemetry.displayListKnown,
               telemetry.displays.contains(where: { $0.id == keeperID && $0.isVirtual }) {
                try removeWorkDisplays(ids, revision: revision)
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw WorkDisplayError.keeperUnavailable
    }
}

// MARK: - Optional workstation monitoring

extension AppState {
    enum MonitoringFeature: String { case performance, tasks }

    func setMonitoring(_ feature: MonitoringFeature, enabled: Bool) {
        guard !stopping, let configuration,
              configuration.save(["monitoring." + feature.rawValue: String(enabled)]),
              let preferences = configuration.preferences else { return }
        applyMonitoring(preferences)
        monitoringChanged()
    }

    private func applyMonitoring(_ preferences: PowerPreferences) {
        if performanceEnabled != preferences.performance {
            performanceEnabled = preferences.performance
            performance.reset()
            if performanceEnabled {
                let now = Date()
                performance.sample(now: now)
                lastMonitoringTick = now
            }
        }
        if tasksEnabled != preferences.tasks {
            tasksEnabled = preferences.tasks
            if !tasksEnabled {
                tasks.clear()
                activity.forgetTasks()
            }
        }
    }

    func setMonitoringSharing(_ enabled: Bool) {
        guard !stopping else { return }
        shareMonitoring = enabled
        defaults.set(enabled, forKey: PrefKeys.shareMonitoring)
        // Immediately replace any shared data on connected phones, including on opt-out.
        broadcastSnapshot()
    }

    func removeTask(source: String, id: String) throws {
        try tasks.remove(source: source, id: id)
        activity.forgetTasks(id: source + ":" + id)
        monitoringChanged()
    }

    func clearTasks() {
        tasks.clear()
        activity.forgetTasks()
        monitoringChanged()
    }

    func acceptDisplayArrangement() {
        systemMonitor.refreshNow()
        activity.acceptArrangement()
        monitoringChanged()
    }

    func acknowledgeMonitoringGap() {
        activity.acknowledgeGap()
        monitoringChanged()
    }

    private func monitoringChanged() {
        recordDiagnostics()
        if shareMonitoring { lanServer?.broadcastStatus(snapshot) }
    }

    /// Explicit allowlist. No task names, tool identifiers, logs or network
    /// interface names can enter the aggregate sent to a phone.
    var monitoringSummary: MonitoringSummary {
        let sample = performanceEnabled ? performance.latest : nil
        let fresh = sample.flatMap { (0..<5).contains(Date().timeIntervalSince($0.timestamp)) ? $0 : nil }
        let records = tasksEnabled ? tasks.records : nil
        func count(_ state: AgentTaskReport.State) -> Int? {
            records?.filter { !$0.stale && $0.report.state == state }.count
        }
        return MonitoringSummary(
            sampledAt: sample?.timestamp ?? lastMonitoringTick ?? Date(), cpuPercent: fresh?.cpuPercent,
            usedMemoryBytes: fresh?.usedMemoryBytes, totalMemoryBytes: fresh?.totalMemoryBytes,
            receivedBytesPerSecond: fresh?.receivedBytesPerSecond, sentBytesPerSecond: fresh?.sentBytesPerSecond,
            runningTasks: count(.running), waitingTasks: count(.waiting), failedTasks: count(.failed),
            staleTasks: records?.filter(\.stale).count, activeAlerts: activity.alerts.map(\.rawValue),
            displayInterruptions: activity.interruptions, disconnectedDisplays: activity.missingCount)
    }
}

// MARK: - Outbound, paired-only relay channels
extension AppState {
    func setRelayEnabled(_ enabled: Bool) {
        guard !stopping else { return }
        let saved = configuration?.save(["network.relay.enabled": String(enabled)]) ?? true
        guard saved || !enabled else { return }
        defaults.set(true, forKey: PrefKeys.checkedRelayDefault)
        relayEnabled = enabled
        syncRelays()
    }

    private func syncRelays() {
        guard !stopping else { return }
        if relayEnabled, lanServer == nil { startLANServer() }
        for peer in pairedPeers { reloadRelays(for: peer) }
        if !relayEnabled && !lanServerEnabled { stopLANServer() }
    }

    func reloadRelays(for peer: PairedPeer) {
        guard !stopping else { return }
        if !relayEnabled {
            heartbeats.stop(peer.id)
            try? lanServer?.configureRelays([], for: peer.id)
        }
        do {
            let current = try pinnedRelayPeer(peer)
            let entry = try relayProfiles.entry(current) ?? .init(peer: current)
            try applyRelays(entry, for: current)
            if relayEnabled, let watch = entry.heartbeat,
               let route = entry.routes.first(where: { $0.id == watch.routeID }) {
                heartbeats.start(current, route: route, in: entry, restoring: watch.id)
            }
        } catch {
            try? lanServer?.configureRelays([], for: peer.id)
            heartbeats.stop(peer.id, clearSaved: false, cancelRemote: false)
            relayRoutes[peer.id] = nil
            relayLoadFailures.insert(peer.id)
        }
    }

    private func applyRelays(_ entry: RelayProfiles.Entry, for peer: PairedPeer) throws {
        let routes = entry.routes
        if let id = heartbeats.routeIDs[peer.id], !routes.contains(where: { $0.id == id && $0.enabled }) {
            heartbeats.stop(peer.id, clearSaved: false)
        }
        let previous = Dictionary(uniqueKeysWithValues: (relayRoutes[peer.id] ?? []).map { ($0.id, $0.state) })
        let summaries = routes.map { route in
            let old = previous[route.id] ?? .disabled
            let active = relayEnabled && route.enabled
            return RelayStatus(id: route.id, endpoint: route.configuration.endpoint, enabled: route.enabled,
                               state: active ? (old == .disabled ? .connecting : old) : .disabled)
        }
        relayRoutes[peer.id] = summaries.isEmpty ? nil : summaries
        relayLoadFailures.remove(peer.id)
        if relayEnabled {
            guard let lanServer else { throw RelayError.unavailable }
            try lanServer.configureRelays(routes, for: peer.id)
        }
    }

    /// v1.0.1 wrote "false" even before the user had any routes. Only
    /// migrate the exact generated network block once, and only on a Mac
    /// with no stored routes for *any* peer. A read error is never absence.
    private func migrateDefaultRelay(in session: ConfigurationSession) {
        guard !defaults.bool(forKey: PrefKeys.checkedRelayDefault),
              !remoteStorageUnavailable, session.problem == nil, let document = session.document else { return }
        let previous = """
          "network": {
            "lan": { "enabled": true },
            "relay": { "enabled": false }
          },
        """
        let source = String(decoding: document.data, as: UTF8.self)
        if source.contains("// Caffeinate preferences. Timers and pairing data stay outside this file."),
           source.contains(previous) {
            do {
                if try pairedPeers.allSatisfy({ try relayProfiles.entry($0) == nil }),
                   !session.save(["network.relay.enabled": "true"]) { return }
            } catch { return }
        }
        defaults.set(true, forKey: PrefKeys.checkedRelayDefault)
    }

    private func automaticRelay(for peer: PairedPeer, serverID: UUID) -> RelayConfiguration? {
        guard self.serverID == serverID, lanServerEnabled, relayEnabled,
              !Task.isCancelled, configuration?.problem == nil,
              let current = try? pinnedRelayPeer(peer) else { return nil }
        do {
            guard let entry = try relayProfiles.automaticRoute(for: current) else { return nil }
            try applyRelays(entry, for: current)
            return entry.routes.first { $0.enabled && $0.configuration.isAutomaticHosted }?.configuration
        } catch {
            relayLoadFailures.insert(current.id)
            return nil
        }
    }

    private func pinnedRelayPeer(_ peer: PairedPeer) throws -> PairedPeer {
        guard !stopping, !remoteStorageUnavailable, let current = trustStore.peer(id: peer.id),
              current.identityPublicKey == peer.identityPublicKey else {
            throw CaffeinateCryptoError.unauthorizedPeer
        }
        return current
    }

    // Mutations read the current record, including any asynchronous heartbeat
    // confirmation. A failed Keychain write leaves active channels untouched.
    private func editRelays(for peer: PairedPeer, _ edit: (inout RelayProfiles.Entry) throws -> Void) throws {
        let current = try pinnedRelayPeer(peer)
        var entry = try relayProfiles.entry(current) ?? .init(peer: current)
        try edit(&entry)
        if let watch = entry.heartbeat, !entry.routes.contains(where: { $0.id == watch.routeID && $0.enabled }) {
            entry.heartbeat = nil
        }
        try relayProfiles.save(entry, peer: current)
        do { try applyRelays(entry, for: current) }
        catch {
            reloadRelays(for: current)
            throw error
        }
    }

    /// Retained for single-route callers. Never replace multiple routes implicitly.
    func configureRelay(_ config: RelayConfiguration, for peer: PairedPeer) throws {
        try editRelays(for: peer) { entry in
            guard entry.routes.count <= 1 else { throw RelayError.invalidConfiguration }
            entry.routes = [RelayRoute(configuration: config)]
        }
    }

    func addRelay(_ config: RelayConfiguration, for peer: PairedPeer) throws {
        try editRelays(for: peer) { $0.add(config) }
    }

    func replaceRelay(_ routeID: UUID, with config: RelayConfiguration, for peer: PairedPeer) throws {
        try editRelays(for: peer) { entry in
            guard let index = entry.routes.firstIndex(where: { $0.id == routeID }) else { throw RelayError.invalidConfiguration }
            // A fresh ID invalidates pending callbacks and the old route's opt-in.
            entry.routes[index] = RelayRoute(configuration: config, enabled: entry.routes[index].enabled)
            if !entry.manuallyOrdered, config.isHosted {
                let hosted = entry.routes.remove(at: index)
                entry.routes.append(hosted)
            }
        }
    }

    func setRelayRouteEnabled(_ enabled: Bool, routeID: UUID, for peer: PairedPeer) throws {
        try editRelays(for: peer) { entry in
            guard let index = entry.routes.firstIndex(where: { $0.id == routeID }) else { throw RelayError.invalidConfiguration }
            entry.routes[index].enabled = enabled
        }
    }

    func moveRelay(_ routeID: UUID, up: Bool, for peer: PairedPeer) throws {
        try editRelays(for: peer) { entry in
            guard let index = entry.routes.firstIndex(where: { $0.id == routeID }) else { throw RelayError.invalidConfiguration }
            let to = index + (up ? -1 : 1)
            guard entry.routes.indices.contains(to) else { throw RelayError.invalidConfiguration }
            entry.routes.swapAt(index, to)
            entry.manuallyOrdered = true
        }
    }

    func removeRelay(_ routeID: UUID, for peer: PairedPeer) throws {
        try editRelays(for: peer) { entry in
            guard let index = entry.routes.firstIndex(where: { $0.id == routeID }) else { throw RelayError.invalidConfiguration }
            entry.routes.remove(at: index)
        }
    }

    func setHeartbeat(_ enabled: Bool, for peer: PairedPeer, routeID: UUID) {
        guard relayEnabled, let current = try? pinnedRelayPeer(peer) else { return }
        if !enabled {
            if heartbeats.routeIDs[current.id] == routeID { heartbeats.stop(current.id) }
            return
        }
        do {
            guard let entry = try relayProfiles.entry(current),
                  let route = entry.routes.first(where: { $0.id == routeID && $0.enabled }),
                  entry.heartbeat == nil || entry.heartbeat?.routeID == routeID else { return }
            heartbeats.start(current, route: route, in: entry, restoring: entry.subscription)
        } catch { lastErrorMessage = error.localizedDescription }
    }

    func retryRelay(_ routeID: UUID, for peer: PairedPeer) {
        guard relayEnabled, let lanServer, (try? pinnedRelayPeer(peer)) != nil,
              let index = relayRoutes[peer.id]?.firstIndex(where: { $0.id == routeID && $0.enabled }) else { return }
        do { try lanServer.retryRelay(routeID, for: peer.id) }
        catch { relayRoutes[peer.id]?[index].state = .failed(.invalidConfiguration) }
    }

    func forgetRelay(_ peerID: UUID) {
        heartbeats.stop(peerID, clearSaved: false)
        try? lanServer?.configureRelays([], for: peerID)
        relayRoutes[peerID] = nil
        relayLoadFailures.remove(peerID)
        do { try relayProfiles.remove(peerID) }
        catch {
            lastErrorMessage = String(localized: "Could not remove the saved relay credentials from Keychain.")
            relayLoadFailures.insert(peerID)
        }
    }
}
