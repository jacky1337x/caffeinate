import CaffeinateCore
import CoreGraphics
import Foundation
import Observation

/// Hold a single lightweight screen. A successful allocation alone does not say
/// whether the display is online, or whether macOS will allow clamshell use.
@MainActor
@Observable
final class VirtualDisplayKeeper {
    struct Handle {
        let id: CGDirectDisplayID
        let owner: AnyObject
    }
    typealias Create = @MainActor (@escaping @Sendable () -> Void) -> Handle?

    private let create: Create
    private let online: (CGDirectDisplayID) -> Bool
    private let delay: Duration
    private var handle: Handle?
    private var generation = UUID()
    private var required = false
    private var attempts = 0
    private var stableSince: ContinuousClock.Instant?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored var onChange: ((DisplayEvent) -> Void)?
    private(set) var isActive = false
    private(set) var error: String?
    var activeDisplayID: CGDirectDisplayID? { handle?.id }
    var isPreparing: Bool { required && !isActive && error == nil }

    init(create: @escaping Create = { VirtualDisplayRuntime()?.create(terminated: $0) },
         online: @escaping (CGDirectDisplayID) -> Bool = { CGDisplayIsOnline($0) != 0 },
         delay: Duration = .seconds(1)) {
        self.create = create
        self.online = online
        self.delay = delay
    }

    func reconcile(required: Bool) {
        if !required {
            let hadDisplay = handle != nil
            self.required = false
            invalidate()
            attempts = 0
            error = nil
            if hadDisplay { onChange?(DisplayEvent(.virtualDisplayUnmounted)) }
            return
        }
        self.required = true
        if let handle {
            if online(handle.id) {
                if !isActive {
                    pending?.cancel()
                    pending = nil
                    isActive = true
                    stableSince = .now
                    onChange?(DisplayEvent(.virtualDisplayMounted))
                }
            } else if isActive {
                lost(.offline)
            }
        } else if pending == nil && error == nil {
            mount()
        }
    }

    func retry() {
        guard required, error != nil else { return }
        attempts = 0
        error = nil
        mount()
    }

    private func mount() {
        attempts += 1
        let token = UUID()
        generation = token
        handle = create { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.lost(.terminated)
            }
        }
        guard let handle else {
            lost(.creationFailed)
            return
        }
        let id = handle.id
        if online(id) {
            reconcile(required: true)
        } else {
            schedule { keeper in
                if keeper.online(id) {
                    keeper.reconcile(required: true)
                } else {
                    keeper.lost(.timedOut)
                }
            }
        }
    }

    private func lost(_ failure: DisplayEvent.VirtualDisplayFailure) {
        if let stableSince, stableSince.duration(to: .now) >= .seconds(30) { attempts = 0 }
        invalidate()
        if attempts < 3 {
            schedule { $0.mount() }
        } else {
            error = String(localized: "Virtual display unavailable. Check your display settings and try again.")
        }
        onChange?(DisplayEvent(.virtualDisplayUnmounted, context: .init(failure: failure, retrying: error == nil)))
    }

    private func schedule(_ action: @escaping @MainActor (VirtualDisplayKeeper) -> Void) {
        let token = generation
        pending = Task { [weak self, delay] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.required, token == self.generation else { return }
            self.pending = nil
            action(self)
        }
    }

    private func invalidate() {
        // Invalidate callbacks before releasing the underlying display.
        generation = UUID()
        pending?.cancel()
        pending = nil
        handle = nil
        isActive = false
        stableSince = nil
    }
}

/// Resolve the complete private API before allocating even a descriptor.
/// A missing class, a changed method or a failed initializer follows the
/// existing creation-failure path in both display managers.
@MainActor
struct VirtualDisplayRuntime {
    static let vendor: UInt32 = 0xCAFE
    static let keeperProduct: UInt32 = 1
    static let workProduct: UInt32 = 2

    private let descriptorClass: AnyClass
    private let settingsClass: AnyClass
    private let modeClass: AnyClass
    private let displayClass: AnyClass

    init?(lookup: (String) -> AnyClass? = NSClassFromString) {
        func checked(_ name: String, _ api: Protocol) -> AnyClass? {
            guard let type = lookup(name) as? NSObject.Type, CaffDisplayClassMatches(type, api) else { return nil }
            return type
        }
        guard let descriptor = checked("CGVirtualDisplayDescriptor", CaffDisplayDescriptor.self),
              let settings = checked("CGVirtualDisplaySettings", CaffDisplaySettings.self),
              let mode = checked("CGVirtualDisplayMode", CaffDisplayMode.self),
              let display = checked("CGVirtualDisplay", CaffDisplay.self) else { return nil }
        descriptorClass = descriptor
        settingsClass = settings
        modeClass = mode
        displayClass = display
    }

    func create(profile: WorkDisplayProfile? = nil,
                terminated: @escaping @Sendable () -> Void) -> VirtualDisplayKeeper.Handle? {
        if let profile, (try? WorkDisplayProfile.validate([profile])) == nil { return nil }
        let width = UInt32(profile?.width ?? 1280)
        let height = UInt32(profile?.height ?? 720)
        let hiDPI = profile?.hiDPI == true
        // The descriptor uses pixels. Modes use desktop points before rotation.
        let pointsWide = hiDPI ? width / 2 : width
        let pointsHigh = hiDPI ? height / 2 : height
        guard let descriptor = CaffNewDisplayDescriptor(descriptorClass),
              let settings = CaffNewDisplaySettings(settingsClass),
              let mode = CaffNewDisplayMode(modeClass, pointsWide, pointsHigh, Double(profile?.refreshRate ?? 60))
        else { return nil }

        let queue = profile.map { "com.caffeinate.work-display.\($0.serial)" } ?? "com.caffeinate.virtual-display"
        descriptor.setQueue(DispatchQueue(label: queue, qos: .userInitiated))
        descriptor.setName(profile?.name ?? "Caffeinate Keep-Alive")
        descriptor.setVendorID(Self.vendor)
        descriptor.setProductID(profile == nil ? Self.keeperProduct : Self.workProduct)
        descriptor.setSerialNum(profile?.serial ?? 1)
        descriptor.setMaxPixelsWide(width)
        descriptor.setMaxPixelsHigh(height)
        if let profile {
            CaffSetAdditionalSerial(descriptor, profile.serial)
            let millimetersPerPoint = 25.4 / 110.0
            descriptor.setSizeInMillimeters(CGSize(width: Double(pointsWide) * millimetersPerPoint,
                                                  height: Double(pointsHigh) * millimetersPerPoint))
        } else {
            descriptor.setSizeInMillimeters(CGSize(width: 310, height: 174))
        }
        descriptor.setRedPrimary(CGPoint(x: 0.64, y: 0.33))
        descriptor.setGreenPrimary(CGPoint(x: 0.30, y: 0.60))
        descriptor.setBluePrimary(CGPoint(x: 0.15, y: 0.06))
        descriptor.setWhitePoint(CGPoint(x: 0.3127, y: 0.3290))
        descriptor.setTerminationHandler { @Sendable _, _ in terminated() }

        settings.setHiDPI(hiDPI ? 1 : 0)
        settings.setRotation(UInt32(profile?.rotation ?? 0))
        settings.setModes([mode])
        guard let display = CaffNewDisplay(displayClass, descriptor), display.apply(settings) else { return nil }
        let id = display.displayID()
        guard id != kCGNullDirectDisplay else { return nil }
        return .init(id: id, owner: display)
    }
}
