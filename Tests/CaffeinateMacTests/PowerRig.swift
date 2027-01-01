import CaffeinateCore
import Foundation
import Testing

@MainActor
final class PowerRig {
    let configFile: ConfigFile?
    let storage: InMemorySecureStorage
    let workDisplays: WorkDisplayManager
    let performance: PerformanceMonitor
    var lockRequests = 0
    let domain = "caffeinate.test." + UUID().uuidString
    lazy var defaults = UserDefaults(suiteName: domain)!
    var sample = SystemTelemetry(isOnACPower: true)
    lazy var monitor = SystemMonitor { [unowned self] in
        var reading = self.sample
        reading.systemSleepDisabled = self.disabled
        return reading
    }
    var failAssertions = false
    var created = 0
    var callbacks: [@Sendable () -> Void] = []
    var online = true
    var failMount = false
    var lockAccepted = true
    var writes: [Bool] = []
    var disabled: Bool? = false
    var pausedWrite: CheckedContinuation<Void, Never>?
    var delayNextWrite = false
    var deny = false
    var ids: UInt32 = 0
    var held: Set<UInt32> = []
    lazy var assertions = PowerAssertionManager(acquire: { [unowned self] _, _ in
        if self.failAssertions { return nil }
        self.ids += 1
        self.held.insert(self.ids)
        return self.ids
    }, release: { [unowned self] in self.held.remove($0) })
    lazy var keeper = VirtualDisplayKeeper(create: { [unowned self] callback in
        self.created += 1
        self.callbacks.append(callback)
        guard !self.failMount else { return nil }
        return .init(id: UInt32(self.created), owner: NSObject())
    }, online: { [unowned self] _ in self.online }, delay: .milliseconds(5))
    lazy var sleep = SystemSleepController(defaults: defaults, read: { [unowned self] in self.disabled },
        writeSynchronously: { [unowned self] value in
            self.writes.append(value)
            self.disabled = value
        }, write: { [unowned self] value in
            self.writes.append(value)
            if self.delayNextWrite {
                self.delayNextWrite = false
                await withCheckedContinuation { self.pausedWrite = $0 }
            }
            if self.deny { throw SystemSleepControlError.executionFailed("cancelled") }
            self.disabled = value
        })
    lazy var app = AppState(defaults: defaults, configFile: configFile, storage: storage, monitor: monitor,
                            assertions: assertions, keeper: keeper, workDisplays: workDisplays, performance: performance, sleep: sleep,
                            lockTimeout: .milliseconds(10), requestLock: { [unowned self] in
                                self.lockRequests += 1
                                return self.lockAccepted
                            })

    init(displays: [DisplayInfo] = [], known: Bool = true, configFile: ConfigFile? = nil,
         workDisplays: WorkDisplayManager? = nil, performance: PerformanceMonitor? = nil,
         storage: InMemorySecureStorage = InMemorySecureStorage(), bootstrap: Bool = true,
         prepare: (UserDefaults) -> Void = { _ in }) {
        self.storage = storage
        self.workDisplays = workDisplays ?? WorkDisplayManager(driver: .init(
            create: { _, _ in nil }, online: { _, _ in false }, configure: { _, _ in false }, observe: { _ in nil }
        ))
        self.configFile = configFile
        self.performance = performance ?? PerformanceMonitor { .init() }
        sample.displays = displays
        sample.displayListKnown = known
        defaults.set(false, forKey: "caffeinate.lanServerEnabled")
        prepare(defaults)
        if bootstrap { app.bootstrap() }
    }

    deinit {
        UserDefaults.standard.removePersistentDomain(forName: domain)
    }

    func setDisplays(_ displays: [DisplayInfo]?) {
        sample.displays = displays ?? []
        sample.displayListKnown = displays != nil
        monitor.refreshNow()
    }

    func send(ac: Bool, locked: Bool) {
        sample.isOnACPower = ac
        sample.isScreenLocked = locked
        monitor.refreshNow()
    }

    func waitForWrite() async throws {
        for _ in 0..<100 {
            if pausedWrite != nil { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        throw SystemSleepControlError.notConfirmed
    }
}
