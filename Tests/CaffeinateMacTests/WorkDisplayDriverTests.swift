import CoreGraphics
import Foundation
import Testing

// Exercise the same Objective-C dispatch as the system classes. No fixture
// formally adopts a bridge protocol or calls WindowServer.
@objcMembers private class TestDescriptor: NSObject {
    var queue: DispatchQueue?
    var name = ""
    var productID: UInt32 = 0, vendorID: UInt32 = 0, serialNum: UInt32 = 0
    var maxPixelsWide: UInt32 = 0, maxPixelsHigh: UInt32 = 0
    var sizeInMillimeters = CGSize.zero
    var redPrimary = CGPoint.zero, greenPrimary = CGPoint.zero, bluePrimary = CGPoint.zero, whitePoint = CGPoint.zero
    var terminationHandler: ((AnyObject, AnyObject?) -> Void)?
}

@objcMembers private final class TestWorkDescriptor: TestDescriptor {
    var serialNumber: UInt32 = 0
}

@objcMembers private final class TestMode: NSObject {
    let width, height: UInt32
    let rate: Double

    init(width: UInt32, height: UInt32, refreshRate: Double) {
        self.width = width
        self.height = height
        rate = refreshRate
    }
}

@objcMembers private class IncompleteSettings: NSObject {
    var hiDPI: UInt32 = 0
    var modes: [TestMode] = []
}

@objcMembers private final class IncompatibleSettings: IncompleteSettings {
    var rotation: Double = 0
}

@objcMembers private final class TestSettings: IncompleteSettings {
    var rotation: UInt32 = 0
}

@objcMembers private final class TestScreen: NSObject {
    let descriptor: TestDescriptor
    let displayID: UInt32 = 42
    var settings: TestSettings?
    init(descriptor: TestDescriptor) { self.descriptor = descriptor }
    func applySettings(_ settings: TestSettings) -> Bool {
        self.settings = settings
        return true
    }
}

@MainActor
struct WorkDisplayDriverTests {
    private let classes: [String: AnyClass] = [
        "CGVirtualDisplayDescriptor": TestDescriptor.self,
        "CGVirtualDisplaySettings": TestSettings.self,
        "CGVirtualDisplayMode": TestMode.self,
        "CGVirtualDisplay": TestScreen.self
    ]

    @Test func missingClassOrIncompatibleSelectorDisablesCreation() {
        for missing in classes.keys {
            let api = VirtualDisplayRuntime { $0 == missing ? nil : classes[$0] }
            #expect(api == nil)
        }
        for settings in [IncompleteSettings.self, IncompatibleSettings.self] as [AnyClass] {
            let api = VirtualDisplayRuntime { $0 == "CGVirtualDisplaySettings" ? settings : classes[$0] }
            #expect(api == nil)
        }
    }

    @Test func keeperUsesCheckedDescriptorAndForwardsTermination() async throws {
        let api = try #require(VirtualDisplayRuntime { classes[$0] })
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let handle = try #require(api.create { continuation.yield() })
        let screen = try #require(handle.owner as? TestScreen)
        let settings = try #require(screen.settings)
        let mode = try #require(settings.modes.first)
        #expect(handle.id == 42 && screen.descriptor.productID == 1 && screen.descriptor.serialNum == 1)
        #expect(settings.hiDPI == 0 && mode.width == 1280 && mode.height == 720 && mode.rate == 60)
        let callback = try #require(screen.descriptor.terminationHandler)
        callback(screen, nil)
        continuation.finish()
        var iterator = stream.makeAsyncIterator()
        #expect(await iterator.next() != nil)
    }

    @Test(arguments: [false, true])
    func workModeUsesDesktopPointsAndOptionalSerialSetter(hasAdditionalSerial: Bool) throws {
        let api = try #require(VirtualDisplayRuntime { name in
            if hasAdditionalSerial && name == "CGVirtualDisplayDescriptor" { return TestWorkDescriptor.self }
            return classes[name]
        })
        let profile = WorkDisplayProfile(id: UUID(), serial: 123, name: "Test", width: 3840, height: 2160,
                                         refreshRate: 120, hiDPI: true, rotation: 90, placement: .automatic)
        let handle = try #require(api.create(profile: profile) {})
        let screen = try #require(handle.owner as? TestScreen)
        let descriptor = screen.descriptor
        let settings = try #require(screen.settings)
        let mode = try #require(settings.modes.first)
        #expect(descriptor.productID == 2 && descriptor.serialNum == 123)
        if hasAdditionalSerial { #expect((descriptor as? TestWorkDescriptor)?.serialNumber == 123) }
        #expect(descriptor.maxPixelsWide == 3840 && descriptor.maxPixelsHigh == 2160)
        #expect(settings.hiDPI == 1 && settings.rotation == 90)
        #expect(mode.width == 1920 && mode.height == 1080 && mode.rate == 120)
    }

    @Test func placementTouchesAnActualScreenOnStaggeredDesktops() {
        let desktop = [
            CGRect(x: 0, y: 0, width: 1920, height: 1080),
            CGRect(x: -1080, y: -460, width: 1080, height: 1920),
            CGRect(x: 1920, y: 540, width: 1280, height: 720)
        ]
        let size = CGSize(width: 720, height: 1280)
        let targets: [(WorkDisplayProfile.Placement, CGPoint)] = [
            (.left, CGPoint(x: -1800, y: -460)),
            (.above, CGPoint(x: -1080, y: -1740)),
            (.right, CGPoint(x: 3200, y: 540)),
            (.below, CGPoint(x: -1080, y: 1460))
        ]
        for (side, point) in targets {
            #expect(WorkDisplayDriver.edgeOrigin(side, size: size, desktop: desktop) == point)
            #expect(WorkDisplayDriver.edgeOrigin(side, size: size, desktop: desktop.reversed()) == point)
        }
    }

    @Test func noPositionIsInventedForMissingScreensOrAutomaticLayout() {
        let size = CGSize(width: 1280, height: 720)
        let screen = CGRect(origin: .zero, size: size)
        #expect(WorkDisplayDriver.edgeOrigin(.right, size: size, desktop: []) == nil)
        #expect(WorkDisplayDriver.edgeOrigin(.above, size: size, desktop: [screen, .zero]) == nil)
        #expect(WorkDisplayDriver.edgeOrigin(.left, size: .zero, desktop: [screen]) == nil)
        #expect(WorkDisplayDriver.edgeOrigin(.automatic, size: size, desktop: [screen]) == nil)
        #expect(WorkDisplayDriver.edgeOrigin(.mirrorMain, size: size, desktop: [screen]) == nil)
    }
}
