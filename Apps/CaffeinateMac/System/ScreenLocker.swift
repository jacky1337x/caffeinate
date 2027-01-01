import Darwin
import Foundation

/// Finding the entry point and requesting a lock are separate from observing
/// whether the session actually locked.
@MainActor
enum ScreenLocker {
    private typealias SACLockScreenImmediateFunc = @convention(c) () -> Void

    static var isAvailable: Bool { withLockSymbol { _ in } }

    @discardableResult
    static func lockImmediately() -> Bool {
        withLockSymbol { symbol in
            let lock = unsafeBitCast(symbol, to: SACLockScreenImmediateFunc.self)
            lock()
        }
    }

    private static func withLockSymbol(_ action: (UnsafeMutableRawPointer) -> Void) -> Bool {
        let path = "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login"
        guard let handle = dlopen(path, RTLD_LAZY | RTLD_LOCAL) else { return false }
        defer { dlclose(handle) }
        guard let symbol = dlsym(handle, "SACLockScreenImmediate") else { return false }
        action(symbol)
        return true
    }
}
