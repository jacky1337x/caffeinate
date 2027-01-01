import CaffeinateCore
import SwiftUI
import UIKit
#if DEBUG && targetEnvironment(simulator)
import Network
#endif

extension RemoteStore {
    convenience init() {
        #if DEBUG && targetEnvironment(simulator)
        // UI tests can also be launched from Xcode on a previously used simulator.
        // Keep both the user's existing peers and the test's temporary keys isolated.
        if ProcessInfo.processInfo.environment["CAFFEINATE_UI_TEST_LOOPBACK"] == "1" {
            let directory = URL.applicationSupportDirectory.appending(path: "UITestDiagnostics", directoryHint: .isDirectory)
            self.init(clientName: "Test iPhone", trustStore: TrustStore(storage: InMemorySecureStorage()),
                      routeStorage: InMemorySecureStorage(), browseBonjour: false,
                      diagnostics: PhoneDiagnostics(directory: directory), allowRelayConnections: false) { _ in }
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
                #if DEBUG && targetEnvironment(simulator)
                .onChange(of: store.pairedPeers) { _, peers in
                    let environment = ProcessInfo.processInfo.environment
                    guard environment["CAFFEINATE_UI_TEST_LOOPBACK"] == "1",
                          environment["CAFFEINATE_UI_TEST_DISCOVER_PAIRED"] == "1" else { return }
                    store.updateDiscovery(peers.compactMap { peer in
                        guard let number = peer.lastPort, let port = NWEndpoint.Port(rawValue: number) else { return nil }
                        return DiscoveredHost(id: peer.id.uuidString, serviceName: peer.name, deviceId: peer.id,
                                              fingerprint: peer.fingerprint, endpoint: .hostPort(host: "127.0.0.1", port: port))
                    })
                }
                #endif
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
