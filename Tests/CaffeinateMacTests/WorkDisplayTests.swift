import CaffeinateCore
import Foundation
import Testing

private final class DisplayBundleMarker: NSObject {}

@MainActor
private final class SimulatedDesktop {
    var callbacks: [@Sendable () -> Void] = []
    var placements: [WorkDisplayProfile.Placement] = []
    var online = true
    var denyCreation = false
    var denyPlacement = false
    weak var lastOwner: NSObject?
    lazy var manager = WorkDisplayManager(driver: .init(
        create: { [unowned self] _, callback in
            if self.denyCreation { return nil }
            self.callbacks.append(callback)
            let owner = NSObject()
            self.lastOwner = owner
            return .init(id: 100 + UInt32(self.callbacks.count), owner: owner)
        },
        online: { [unowned self] _, _ in self.online },
        configure: { [unowned self] _, profile in
            self.placements.append(profile.placement)
            return !self.denyPlacement
        },
        observe: { _ in
            .init(pixelWidth: 2560, pixelHeight: 1440, logicalWidth: 1280, logicalHeight: 720,
                  refreshRate: 59.94, rotation: 0, mirrorSource: nil)
        }
    ))
}

@MainActor
struct WorkDisplayTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var file: ConfigFile { ConfigFile(url: root.appending(path: "config.jsonc")) }
    private let desktop = SimulatedDesktop()
    private var manager: WorkDisplayManager { desktop.manager }
    private let first = WorkDisplayProfile(id: UUID(), serial: 42, name: "Studio", width: 3840, height: 2160,
                                           refreshRate: 60, hiDPI: true, rotation: 0, placement: .right)
    private let second = WorkDisplayProfile(id: UUID(), serial: 43, name: "Reader", width: 1920, height: 1080,
                                            refreshRate: 60, hiDPI: false, rotation: 90, placement: .left)

    private func screen(_ id: UInt32, virtual: Bool = true) -> DisplayInfo {
        .init(id: id, name: "Test", width: 1920, height: 1080, isBuiltin: false, isMain: false, isVirtual: virtual)
    }

    private func setup() throws -> PowerRig {
        let rig = PowerRig(configFile: file, workDisplays: manager)
        try rig.app.saveWorkDisplays([first, second], revision: file.currentRevision())
        return rig
    }

    private func stop(_ rig: PowerRig) {
        rig.app.shutdown()
        try? FileManager.default.removeItem(at: root)
    }

    @Test func workDisplaysHaveIndependentOwnersAndNeverSatisfyTheShield() throws {
        let rig = try setup()
        defer { stop(rig) }
        let app = rig.app
        let initial = try file.read()
        #expect(manager.mountedIDs.isEmpty && desktop.callbacks.isEmpty)
        try app.changeWorkDisplay(id: first.id, mounted: true, revision: manager.revision)
        let firstOwner = { [weak owner = desktop.lastOwner] in owner }
        try app.changeWorkDisplay(id: second.id, mounted: true, revision: manager.revision)
        #expect(desktop.placements == [.right, .left])
        #expect(manager.onlineCount == 2 && !app.isVirtualDisplayActive && !rig.keeper.isActive)
        rig.sample.isClamshellClosed = true
        rig.setDisplays([screen(101), screen(102)])
        let report = try #require(app.snapshot.workDisplays)
        #expect(report.map(\.displayID) == [101, 102])
        #expect(report[1].width == 1080 && report[1].height == 1920)
        #expect(report.allSatisfy { $0.canUnmount })
        #expect(!app.snapshot.isProtectedAgainstClamshellDropout)
        #expect(app.displayDropoutCount == 0 && app.telemetry.externalDisplays?.isEmpty == true)
        #expect(app.diagnostics.entries.last?.state.workDisplayCount == 2)
        #expect(throws: WorkDisplayError.lastDisplay) {
            try app.removeWorkDisplays(manager.mountedIDs, revision: manager.revision)
        }
        #expect(firstOwner() != nil && desktop.lastOwner != nil)
        rig.send(ac: true, locked: true)
        rig.setDisplays([screen(1), screen(101), screen(102)])
        #expect(app.virtualDisplayState == .online)
        try app.removeWorkDisplays(manager.mountedIDs, revision: manager.revision)
        #expect(firstOwner() == nil && desktop.lastOwner == nil)
        #expect(rig.keeper.isActive && manager.onlineCount == 0 && manager.saved.count == 2)
        #expect(try file.read().data == initial.data)
        #expect(rig.writes.isEmpty && desktop.placements == [.right, .left])
    }

    @Test func liveArrangementDoesNotRemountOrWriteTheSavedProfile() throws {
        let rig = try setup()
        defer { stop(rig) }
        let app = rig.app
        let original = try file.currentRevision()
        try app.changeWorkDisplay(id: first.id, mounted: true, revision: manager.revision)
        let stale = manager.revision
        try app.arrangeWorkDisplay(first.id, placement: .mirrorMain, revision: stale)
        #expect(manager.placement(first) == .mirrorMain && manager.saved[0].placement == .right)
        #expect(throws: WorkDisplayError.unavailable) {
            try app.arrangeWorkDisplay(first.id, placement: .left, revision: stale)
        }
        desktop.denyPlacement = true
        #expect(throws: WorkDisplayError.arrangementFailed) {
            try app.arrangeWorkDisplay(first.id, placement: .below, revision: manager.revision)
        }
        #expect(manager.placement(first) == .mirrorMain && manager.displayID(first.id) == 101)
        #expect(desktop.callbacks.count == 1 && desktop.placements == [.right, .mirrorMain, .below])
        #expect(try file.currentRevision() == original)
    }

    @Test func creationTimeoutRetryAndObsoleteCallbackAreIsolated() async throws {
        manager.updateProfiles([first, second])
        desktop.denyCreation = true
        #expect(!manager.mount(first.id) && manager.state(of: first.id) == .failed)
        desktop.denyCreation = false
        desktop.online = false
        let start = ContinuousClock.now
        #expect(manager.mount(first.id, now: start))
        #expect(!manager.mount(first.id))
        #expect(manager.state(of: first.id) == .connecting && manager.displayID(first.id) == nil)
        #expect(desktop.placements.isEmpty && desktop.lastOwner != nil)
        manager.refresh(now: start.advanced(by: .seconds(6)))
        #expect(manager.state(of: first.id) == .failed && desktop.lastOwner == nil)
        desktop.online = true
        desktop.denyPlacement = true
        #expect(manager.mount(first.id))
        #expect(manager.state(of: first.id) == .online && !manager.placementAccepted(first.id))
        #expect(manager.observed(first.id)?.pixelWidth == 2560)
        let obsolete = try #require(desktop.callbacks.first)
        obsolete()
        await Task.yield()
        #expect(manager.displayID(first.id) == 102)
        let current = try #require(desktop.callbacks.last)
        current()
        for _ in 0..<20 where manager.onlineCount > 0 { await Task.yield() }
        #expect(manager.state(of: first.id) == .failed && desktop.lastOwner == nil)
    }

    @Test func reloadAndRollbackDoNotRecreateOrDropAnActiveDesktop() throws {
        let rig = try setup()
        defer { stop(rig) }
        let session = try #require(rig.app.configuration)
        try rig.app.changeWorkDisplay(id: first.id, mounted: true, revision: manager.revision)
        let stale = manager.revision
        var renamed = first
        renamed.name = "Future"
        try rig.app.saveWorkDisplays([renamed], revision: file.currentRevision())
        #expect(manager.profiles == [first] && manager.saved == [renamed])
        #expect(throws: WorkDisplayError.unavailable) {
            try rig.app.changeWorkDisplay(id: first.id, mounted: false, revision: stale)
        }
        try file.read().replacingWorkDisplays([]).data.write(to: file.url, options: .atomic)
        #expect(session.reload())
        #expect(manager.saved.isEmpty && manager.profiles == [first] && manager.onlineCount == 1)
        let proposal = try #require(session.previewRestore())
        #expect(proposal.summary.contains("Future"))
        session.rollback(proposal)
        #expect(manager.saved == [renamed] && manager.profiles == [first])
        try rig.app.removeWorkDisplays([first.id], revision: manager.revision)
        #expect(manager.profiles == [renamed] && desktop.callbacks.count == 1)
        rig.app.shutdown()
        let next = PowerRig(configFile: file, workDisplays: WorkDisplayManager(driver: .init(
            create: { _, _ in Issue.record("Unexpected mount on restart"); return nil },
            online: { _, _ in false }, configure: { _, _ in false }, observe: { _ in nil }
        )))
        defer { next.app.shutdown() }
        #expect(next.workDisplays.profiles == [renamed] && next.workDisplays.mountedIDs.isEmpty)
    }

    @Test func lastScreenProtectionRechecksCurrentInventoryAndKeepsFailedSwap() async throws {
        let rig = try setup()
        defer { stop(rig) }
        let app = rig.app
        rig.sample.isClamshellClosed = true
        rig.setDisplays([screen(9, virtual: false)])
        try app.changeWorkDisplay(id: first.id, mounted: true, revision: manager.revision)
        #expect(app.workDisplayStatuses.first?.canUnmount == true)
        let revision = manager.revision
        rig.setDisplays(nil)
        #expect(app.workDisplayStatuses.first?.canUnmount == false)
        #expect(throws: WorkDisplayError.lastDisplay) {
            try app.changeWorkDisplay(id: first.id, mounted: false, revision: revision)
        }
        rig.setDisplays([screen(101)])
        rig.failMount = true
        await #expect(throws: WorkDisplayError.keeperUnavailable) {
            try await app.protectAndRemoveWorkDisplays([first.id], revision: revision)
        }
        #expect(manager.onlineCount == 1 && !rig.keeper.isActive && desktop.lastOwner != nil)
        rig.failMount = false
        app.retryDisplay()
        let keeper = try #require(rig.keeper.activeDisplayID)
        rig.setDisplays([screen(101), screen(keeper)])
        try await app.protectAndRemoveWorkDisplays([first.id], revision: revision)
        #expect(manager.onlineCount == 0 && rig.keeper.isActive && rig.writes.isEmpty)
    }

    @Test func unreadableConfigDisablesRemoteMutationsButLocalRemovalIsAvailable() throws {
        let rig = try setup()
        defer { stop(rig) }
        try rig.app.changeWorkDisplay(id: first.id, mounted: true, revision: manager.revision)
        try Data("{".utf8).write(to: file.url, options: .atomic)
        #expect(rig.app.configuration?.reload() == false)
        #expect(rig.app.workDisplayStatuses.allSatisfy { !$0.canMount && !$0.canUnmount })
        #expect(throws: WorkDisplayError.unavailable) {
            try rig.app.changeWorkDisplay(id: first.id, mounted: false, revision: manager.revision)
        }
        try rig.app.removeWorkDisplays([first.id], revision: manager.revision)
        #expect(manager.mountedIDs.isEmpty)
    }

    @Test func safetyTransitionsReleaseAllHandlesWithoutReplayingMounts() throws {
        let rig = try setup()
        defer { stop(rig) }
        let app = rig.app
        func mount() throws { try app.changeWorkDisplay(id: first.id, mounted: true, revision: manager.revision) }
        try mount()
        rig.send(ac: true, locked: true)
        rig.send(ac: true, locked: false)
        #expect(manager.mountedIDs.isEmpty && !rig.keeper.isActive)
        app.setClamshellStrategy(.virtualDisplayAlways)
        try mount()
        rig.send(ac: true, locked: true)
        rig.send(ac: true, locked: false)
        #expect(manager.onlineCount == 1 && rig.keeper.isActive)
        rig.send(ac: false, locked: false)
        #expect(manager.onlineCount == 0 && !rig.keeper.isActive && desktop.lastOwner == nil)
        #expect(throws: WorkDisplayError.unavailable) { try mount() }
        rig.send(ac: true, locked: false)
        #expect(manager.onlineCount == 0 && rig.keeper.isActive)
        try mount()
        app.setAwakeMode(.standard)
        #expect(manager.onlineCount == 0 && !rig.keeper.isActive)
        try mount()
        app.setAwakeMode(.off)
        #expect(manager.onlineCount == 0 && rig.held.isEmpty)
        desktop.online = false
        try mount()
        app.shutdown()
        #expect(manager.mountedIDs.isEmpty && desktop.lastOwner == nil && manager.saved.count == 2)
    }

    @Test func cliValidatesTheSeenRevisionAndNeverBypassesTheLastScreenGuard() async throws {
        let rig = try setup()
        defer { stop(rig) }
        let products = Bundle(for: DisplayBundleMarker.self).bundleURL.deletingLastPathComponent()
        let cli = products.appending(path: "caff")
        let path = file.url.path
        func run(_ arguments: [String], ok: Bool = true) async throws -> ControlReply {
            let invocation = ["--config", path, "--json", "displays"] + arguments
            let (code, data) = try await Task.detached {
                let process = Process()
                let output = Pipe()
                process.executableURL = cli
                process.arguments = invocation
                process.standardOutput = output
                try process.run()
                let body = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                return (process.terminationStatus, body)
            }.value
            let result = try JSONDecoder().decode(ControlReply.self, from: data)
            #expect(result.ok == ok && (code == 0) == ok)
            return result
        }

        let saved = try await run(["list"])
        let revision = try #require(saved.workDisplayRevision?.uuidString)
        let id = first.id.uuidString
        let mounted = try await run(["mount", id, "--revision", revision])
        #expect(mounted.result == "online" && mounted.workDisplays?.first?.displayID == 101)
        _ = try await run(["unmount", id, "--revision", revision], ok: false)
        let current = try #require(mounted.workDisplayRevision?.uuidString)
        rig.sample.isClamshellClosed = true
        rig.setDisplays([screen(101)])
        let blocked = try await run(["unmount", id, "--revision", current], ok: false)
        #expect(blocked.result == "reviewOnMac" && manager.onlineCount == 1)
        rig.setDisplays([screen(101), screen(7, virtual: false)])
        let removed = try await run(["unmount", id, "--revision", current])
        #expect(removed.result == "saved" && manager.mountedIDs.isEmpty)
        #expect(rig.writes.isEmpty && desktop.callbacks.count == 1)
    }
}
