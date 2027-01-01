import CoreGraphics
import Foundation

/// A readback from WindowServer. A zero refresh rate means no rate was reported.
struct WorkDisplayObservation: Equatable, Sendable {
    let pixelWidth: Int
    let pixelHeight: Int
    let logicalWidth: Int
    let logicalHeight: Int
    let refreshRate: Double
    let rotation: Int
    let mirrorSource: UInt32?
}

/// The manager owns the handles. This adapter never retains a display after the
/// manager releases it, and applies placement only to the just-created screen.
@MainActor
struct WorkDisplayDriver {
    let create: @MainActor (WorkDisplayProfile, @escaping @Sendable () -> Void) -> VirtualDisplayKeeper.Handle?
    let online: @MainActor (UInt32, UInt32) -> Bool
    let configure: @MainActor (UInt32, WorkDisplayProfile) -> Bool
    let observe: @MainActor (UInt32) -> WorkDisplayObservation?

    static let live = Self(
        create: { VirtualDisplayRuntime()?.create(profile: $0, terminated: $1) },
        online: { id, serial in isOnline(id) && CGDisplaySerialNumber(id) == serial },
        configure: place, observe: readback
    )

    private static func isOnline(_ id: UInt32) -> Bool {
        id != kCGNullDirectDisplay && CGDisplayIsOnline(id) != 0 &&
            CGDisplayVendorNumber(id) == VirtualDisplayRuntime.vendor &&
            CGDisplayModelNumber(id) == VirtualDisplayRuntime.workProduct
    }

    private static func readback(_ id: UInt32) -> WorkDisplayObservation? {
        guard isOnline(id), let mode = CGDisplayCopyDisplayMode(id),
              let rotation = Int(exactly: CGDisplayRotation(id).rounded()) else { return nil }
        let source = CGDisplayMirrorsDisplay(id)
        return WorkDisplayObservation(pixelWidth: mode.pixelWidth, pixelHeight: mode.pixelHeight,
                                      logicalWidth: mode.width, logicalHeight: mode.height,
                                      refreshRate: mode.refreshRate, rotation: rotation,
                                      mirrorSource: source == kCGNullDirectDisplay ? nil : source)
    }

    /// Success means Quartz accepted the session transaction. It may adjust an
    /// origin or choose a different mode, so report observed properties separately.
    private static func place(_ id: UInt32, profile: WorkDisplayProfile) -> Bool {
        guard isOnline(id), CGDisplaySerialNumber(id) == profile.serial else { return false }
        let source = CGDisplayMirrorsDisplay(id)
        // Changing the primary of an existing mirror group would affect its peers.
        guard source != kCGNullDirectDisplay || CGDisplayIsInMirrorSet(id) == 0 else { return false }
        switch profile.placement {
        case .automatic:
            if source == kCGNullDirectDisplay { return true }
            return commit { CGConfigureDisplayMirrorOfDisplay($0, id, kCGNullDirectDisplay) }
        case .mirrorMain:
            let main = CGMainDisplayID()
            guard main != kCGNullDirectDisplay, main != id, CGDisplayIsOnline(main) != 0,
                  !(CGDisplayVendorNumber(main) == VirtualDisplayRuntime.vendor &&
                    CGDisplayModelNumber(main) == VirtualDisplayRuntime.keeperProduct) else { return false }
            if source == main { return true }
            return commit { CGConfigureDisplayMirrorOfDisplay($0, id, main) }
        case .left, .right, .above, .below:
            guard CGDisplayIsMain(id) == 0, let desktop = otherScreens(excluding: id),
                  let point = edgeOrigin(profile.placement, size: CGDisplayBounds(id).size, desktop: desktop),
                  let x = Int32(exactly: point.x), let y = Int32(exactly: point.y) else { return false }
            // Setting a secondary's origin also removes it from mirroring.
            return commit { CGConfigureDisplayOrigin($0, id, x, y) }
        }
    }

    private static func commit(_ change: (CGDisplayConfigRef) -> CGError) -> Bool {
        var configuration: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configuration) == .success, let configuration else { return false }
        guard change(configuration) == .success else {
            CGCancelDisplayConfiguration(configuration)
            return false
        }
        return CGCompleteDisplayConfiguration(configuration, .forSession) == .success
    }

    private static func otherScreens(excluding id: UInt32) -> [CGRect]? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 256)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success, count < ids.count else { return nil }
        return ids.prefix(Int(count)).filter { $0 != id && CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
            .map { CGDisplayBounds($0) }
    }

    /// Align with a real edge on staggered desktops. The corner of a bounding
    /// box alone could place the new screen in a gap between existing screens.
    static func edgeOrigin(_ placement: WorkDisplayProfile.Placement, size: CGSize, desktop: [CGRect]) -> CGPoint? {
        guard size.width > 0, size.height > 0, desktop.allSatisfy({ !$0.isEmpty && !$0.isInfinite }) else { return nil }
        switch placement {
        case .left:
            return desktop.min { $0.minX < $1.minX }.map { CGPoint(x: $0.minX - size.width, y: $0.minY) }
        case .right:
            return desktop.max { $0.maxX < $1.maxX }.map { CGPoint(x: $0.maxX, y: $0.minY) }
        case .above:
            return desktop.min { $0.minY < $1.minY }.map { CGPoint(x: $0.minX, y: $0.minY - size.height) }
        case .below:
            return desktop.max { $0.maxY < $1.maxY }.map { CGPoint(x: $0.minX, y: $0.maxY) }
        case .automatic, .mirrorMain:
            return nil
        }
    }
}
