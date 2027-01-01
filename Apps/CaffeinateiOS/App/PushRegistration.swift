import Foundation
import UIKit
import UserNotifications

/// APNs registration is shared across all Macs. Never persist a device token.
@MainActor
final class PushRegistration: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    private weak var alerts: ContactAlerts?
    private var waiters: [CheckedContinuation<String, any Error>] = []
    private var timeout: Task<Void, Never>?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func start(_ alerts: ContactAlerts) async {
        self.alerts = alerts
        await alerts.start { [weak self] prompt in
            guard let self else { throw PushIssue.registration }
            return try await self.register(prompt: prompt)
        }
    }

    private func register(prompt: Bool) async throws -> String {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined && prompt {
            guard try await center.requestAuthorization(options: [.alert, .sound]) else { throw PushIssue.permission }
        } else if settings.authorizationStatus != .authorized {
            throw PushIssue.permission
        }
        return try await withCheckedThrowingContinuation { continuation in
            waiters.append(continuation)
            guard waiters.count == 1 else { return }
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                self?.complete(.failure(PushIssue.timeout))
            }
            UIApplication.shared.registerForRemoteNotifications()
        }
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        guard !token.isEmpty else { complete(.failure(PushIssue.registration)); return }
        let hex = token.map { String(format: "%02x", $0) }.joined()
        if waiters.isEmpty {
            // APNs may rotate the token independently of a registration request.
            Task { await alerts?.refresh(token: hex) }
        } else {
            complete(.success(hex))
        }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        complete(.failure(PushIssue.registration))
    }

    private func complete(_ result: Result<String, any Error>) {
        timeout?.cancel()
        timeout = nil
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume(with: result) }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }
}
