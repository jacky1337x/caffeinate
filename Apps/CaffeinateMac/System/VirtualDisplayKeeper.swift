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

    init(create: @escaping Create = VirtualDisplayKeeper.createDisplay,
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

    private static func createDisplay(terminated: @escaping @Sendable () -> Void) -> Handle? {
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.queue = DispatchQueue(label: "com.caffeinate.virtual-display", qos: .userInitiated)
        descriptor.name = "Caffeinate Keep-Alive"
        descriptor.maxPixelsWide = 1280
        descriptor.maxPixelsHigh = 720
        descriptor.sizeInMillimeters = CGSize(width: 310, height: 174)
        descriptor.productID = 0x0001
        descriptor.vendorID = 0xCAFE
        descriptor.serialNum = 0x0001
        descriptor.redPrimary = CGPoint(x: 0.64, y: 0.33)
        descriptor.greenPrimary = CGPoint(x: 0.30, y: 0.60)
        descriptor.bluePrimary = CGPoint(x: 0.15, y: 0.06)
        descriptor.whitePoint = CGPoint(x: 0.3127, y: 0.3290)
        descriptor.terminationHandler = { _, _ in terminated() }

        guard let display = CGVirtualDisplay(descriptor: descriptor) else { return nil }
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 0
        settings.rotation = 0
        settings.modes = [CGVirtualDisplayMode(width: 1280, height: 720, refreshRate: 60.0)]
        guard display.apply(settings) else { return nil }
        return Handle(id: display.displayID, owner: display)
    }
}
