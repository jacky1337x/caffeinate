import AppKit
import CaffeinateCore

/// Run the actual AppKit service host under a disposable launchd label. This
/// entry point is linked only by check-launch-agent.sh, never by either app.
@main @MainActor
struct LaunchAgentProbe {
    static func main() {
        guard let identifier = Bundle.main.bundleIdentifier else { fail("Missing test identifier") }
        let service = identifier.hasSuffix(".service")
        let family = service ? String(identifier.dropLast(".service".count)) : identifier
        let prefix = "com.caffeinate.launchtest."
        guard family.hasPrefix(prefix), let selection = UUID(uuidString: String(family.dropFirst(prefix.count))),
              let defaults = service ? UserDefaults(suiteName: family) : .standard else { fail("Not a disposable test bundle") }
        let endpoint = SessionEndpoint(appIdentifier: family)
        if service {
            let root = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            ServiceHost.run(endpoint: endpoint) { requested in
                let lease = try SessionLease(directory: root.appending(path: "owner"), markRunning: false)
                guard requested == selection,
                      defaults.string(forKey: ServiceRegistration.preference) == requested.uuidString else {
                    throw SessionLease.Failure.unavailable
                }
                try lease.beginSession()
                let state = try makeState(root: root, defaults: defaults)
                return SessionRuntime(lease: lease, state: state, center: NotificationCenter())
            }
        } else {
            guard CommandLine.arguments.count == 2 else { fail("Expected a test phase") }
            let phase = CommandLine.arguments[1]
            if phase == "start" {
                defaults.set(selection.uuidString, forKey: ServiceRegistration.preference)
                defaults.synchronize()
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 25) { exit(2) }
            Task {
                await run(phase: phase, endpoint: endpoint, selection: selection)
                exit(0)
            }
            dispatchMain()
        }
    }

    private static func makeState(root: URL, defaults: UserDefaults) throws -> AppState {
        let config = ConfigFile(url: root.appending(path: "profile/config.jsonc"))
        _ = try config.createIfNeeded(PowerPreferences.initial(mode: .off, lan: false))
        let storage = InMemorySecureStorage()
        _ = TrustStore(storage: storage).localIdentity()
        return AppState(defaults: defaults, configFile: config, storage: storage, owner: .service,
            loopbackOnly: true,
            monitor: SystemMonitor { SystemTelemetry(systemSleepDisabled: false, isOnACPower: true) },
            assertions: PowerAssertionManager(acquire: { _, _ in 1 }, release: { _ in }),
            keeper: VirtualDisplayKeeper(create: { _ in .init(id: 1, owner: NSObject()) }, online: { _ in true }),
            workDisplays: WorkDisplayManager(driver: .init(create: { _, _ in nil }, online: { _, _ in false },
                                                          configure: { _, _ in false }, observe: { _ in nil })),
            performance: PerformanceMonitor { .init() },
            notifications: MonitorNotifications(defaults: defaults, readPermission: { .denied }),
            sleep: SystemSleepController(defaults: defaults, read: { false },
                writeSynchronously: { _ in throw SystemSleepControlError.launchFailed },
                write: { _ in throw SystemSleepControlError.launchFailed }),
            requestLock: { false })
    }

    private static func run(phase: String, endpoint: SessionEndpoint, selection: UUID) async {
        let ui = ServiceClient(selection: selection) { try SessionConnection(service: endpoint) }
        let starting = ["start", "restart", "recover"].contains(phase)
        await ui.connect(startIfNeeded: starting)
        if phase == "inactive" {
            guard ui.inactive && !ui.connected else { fail("Reconnection started a session") }
            print("Read-only reconnection found no owner.")
            return
        }
        guard ui.connected, let status = ui.snapshot?.status, status.owner == .service,
              status.configurationValid, status.sleepChangePending == false else {
            fail("Cannot attach for \(phase): \(ui.problem ?? "invalid status")")
        }
        switch phase {
        case "start", "restart":
            guard status.previousExitInterrupted == false, status.mode == .off,
                  status.expiresAt == nil else { fail("Clean launch inherited a timer") }
            await ui.perform(.mode(.standard, .minutes(30)))
            guard ui.snapshot?.status.expiresAt != nil, ui.snapshot?.status.resources["idle"]?.active == true
            else { fail("Timer or simulated assertion missing") }
        case "resume", "recover":
            guard status.mode == .standard, status.expiresAt != nil,
                  status.previousExitInterrupted == (phase == "recover") else { fail("Lost session or recovery marker") }
        case "quit":
            guard await ui.quit() else { fail("Shutdown reply missing") }
        default:
            fail("Unknown phase")
        }
        ui.detach()
        print("UI process \(getpid()) passed \(phase).")
    }

    private static func fail(_ reason: String) -> Never {
        FileHandle.standardError.write(Data("Agent probe failed: \(reason)\n".utf8))
        exit(1)
    }
}
