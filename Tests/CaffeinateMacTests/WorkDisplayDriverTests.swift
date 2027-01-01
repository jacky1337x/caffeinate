import CoreGraphics
import Testing

@MainActor
struct WorkDisplayDriverTests {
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
