import AppKit

@main @MainActor
enum ServiceMain {
    static func main() {
        ServiceHost.run(endpoint: .production) { selection in
            let lease = try SessionLease.acquire(markRunning: false)
            // Never overlook the GUI's outstanding sleep recovery marker.
            guard let defaults = UserDefaults(suiteName: SessionEndpoint.production.appIdentifier),
                  defaults.string(forKey: ServiceRegistration.preference) == selection.uuidString else {
                throw SessionLease.Failure.unavailable
            }
            try lease.beginSession()
            let state = AppState(defaults: defaults, configFile: .standard, owner: .service)
            return SessionRuntime(lease: lease, state: state, center: NSWorkspace.shared.notificationCenter)
        }
    }
}
