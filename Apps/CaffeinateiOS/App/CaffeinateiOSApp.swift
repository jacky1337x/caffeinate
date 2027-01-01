import CaffeinateCore
import SwiftUI
import UIKit

extension RemoteStore {
    convenience init() {
        #if DEBUG && targetEnvironment(simulator)
        // UI tests can also be launched from Xcode on a previously used simulator.
        // Keep both the user's existing peers and the test's temporary keys isolated.
        if ProcessInfo.processInfo.environment["CAFFEINATE_UI_TEST_LOOPBACK"] == "1" {
            let directory = URL.applicationSupportDirectory.appending(path: "UITestDiagnostics", directoryHint: .isDirectory)
            self.init(clientName: "Test iPhone", trustStore: TrustStore(storage: InMemorySecureStorage()),
                      routeStorage: InMemorySecureStorage(), browseBonjour: false,
                      diagnostics: PhoneDiagnostics(directory: directory)) { _ in }
            return
        }
        #endif
        self.init(clientName: UIDevice.current.name,
                  trustStore: TrustStore(storage: KeychainStorage(service: "com.caffeinate.ios.trust")),
                  routeStorage: KeychainStorage(service: "com.caffeinate.ios.routes"),
                  diagnostics: .persistent()) { feedback in
            let type: UINotificationFeedbackGenerator.FeedbackType = switch feedback {
            case .success: .success
            case .warning: .warning
            case .error: .error
            }
            UINotificationFeedbackGenerator().notificationOccurred(type)
        }
    }
}

@main
struct CaffeinateiOSApp: App {
    @UIApplicationDelegateAdaptor(PushRegistration.self) private var push
    @State private var store = RemoteStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView(store: store)
                .tint(CaffeinateTheme.awakeAmber)
                .task { await push.start(store.contactAlerts) }
                .onAppear {
                    store.startBrowsing()
                }
                .onChange(of: scenePhase) { _, newPhase in
                    switch newPhase {
                    case .active:
                        store.handleSceneBecameActive()
                    case .background:
                        store.handleSceneEnteredBackground()
                    default:
                        break
                    }
                }
        }
    }
}
