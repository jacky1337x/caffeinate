import Darwin
import Foundation

/// Native macOS instant screen lock via `login.framework`'s `SACLockScreenImmediate()`,
/// which requires zero Accessibility permissions and mirrors Cmd+Ctrl+Q lock behavior.
enum ScreenLocker {
    private typealias SACLockScreenImmediateFunc = @convention(c) () -> Void

    @MainActor
    @discardableResult
    static func lockImmediately() -> Bool {
        let path = "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login"
        if let handle = dlopen(path, RTLD_LAZY) {
            defer { dlclose(handle) }
            if let sym = dlsym(handle, "SACLockScreenImmediate") {
                let lockFn = unsafeBitCast(sym, to: SACLockScreenImmediateFunc.self)
                lockFn()
                return true
            }
        }

        // Putting the display to sleep does not confirm a locked user session.
        return false
    }
}
