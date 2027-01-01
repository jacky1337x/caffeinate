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
        create: makeDisplay,
        online: { id, serial in isOnline(id) && CGDisplaySerialNumber(id) == serial },
        configure: place, observe: readback
    )
    private static let vendor: UInt32 = 0xCAFE
    private static let product: UInt32 = 2 // The lock-screen keeper uses product 1.

    private static func makeDisplay(_ profile: WorkDisplayProfile,
                                    terminated: @escaping @Sendable () -> Void) -> VirtualDisplayKeeper.Handle? {
        guard (try? WorkDisplayProfile.validate([profile])) != nil else { return nil }
        let width = UInt32(profile.width)
        let height = UInt32(profile.height)
        let scale: UInt32 = profile.hiDPI ? 2 : 1

        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.queue = DispatchQueue(label: "com.caffeinate.work-display.\(profile.serial)", qos: .userInitiated)
        descriptor.name = profile.name
        descriptor.vendorID = vendor
        descriptor.productID = product
        descriptor.serialNum = profile.serial
        if descriptor.responds(to: NSSelectorFromString("setSerialNumber:")) {
            descriptor.setValue(NSNumber(value: profile.serial), forKey: "serialNumber")
        }
        // The descriptor uses output pixels. The selected mode uses desktop
        // points before rotation, with two backing pixels per point in HiDPI.
        descriptor.maxPixelsWide = width
        descriptor.maxPixelsHigh = height
        let pointsWide = width / scale
        let pointsHigh = height / scale
        let millimetersPerPoint = 25.4 / 110.0
        descriptor.sizeInMillimeters = CGSize(width: Double(pointsWide) * millimetersPerPoint,
                                              height: Double(pointsHigh) * millimetersPerPoint)
        descriptor.redPrimary = CGPoint(x: 0.64, y: 0.33)
        descriptor.greenPrimary = CGPoint(x: 0.30, y: 0.60)
        descriptor.bluePrimary = CGPoint(x: 0.15, y: 0.06)
        descriptor.whitePoint = CGPoint(x: 0.3127, y: 0.3290)
        descriptor.terminationHandler = { _, _ in terminated() }
        guard let display = CGVirtualDisplay(descriptor: descriptor) else { return nil }
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = profile.hiDPI ? 1 : 0
        settings.rotation = UInt32(profile.rotation)
        settings.modes = [CGVirtualDisplayMode(width: pointsWide, height: pointsHigh,
                                               refreshRate: Double(profile.refreshRate))]
        guard display.apply(settings), display.displayID != kCGNullDirectDisplay else { return nil }
        return .init(id: display.displayID, owner: display)
    }

    private static func isOnline(_ id: UInt32) -> Bool {
        id != kCGNullDirectDisplay && CGDisplayIsOnline(id) != 0 &&
            CGDisplayVendorNumber(id) == vendor && CGDisplayModelNumber(id) == product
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
                  !(CGDisplayVendorNumber(main) == vendor && CGDisplayModelNumber(main) == 1) else { return false }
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
