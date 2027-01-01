import CaffeinateCore
import Foundation
import Testing

@MainActor
struct WorkspaceLayoutsTests {
    @Test func presetsAreValidAndNarrowColumnsDoNotModifyTheSavedGrid() {
        for surface in WorkspaceLayout.Surface.allCases {
            for preset in WorkspaceLayout.Preset.allCases {
                let layout = WorkspaceLayout(surface, preset: preset)
                #expect(layout.isValid)
                #expect(layout.rows(compact: true).allSatisfy { $0.count == 1 })
                let rows = layout.rows(compact: false)
                #expect(rows.flatMap { $0 } == layout.items)
                #expect(rows.allSatisfy { $0.count == 1 || ($0.count == 2 && $0.allSatisfy { !$0.fullWidth }) })
            }
        }
        var layout = WorkspaceLayout(.dashboard)
        #expect(layout.rows(compact: false).count == 1)
        layout.resize(.power)
        #expect(layout.rows(compact: false).count == 2)
        layout.resize(.power)
        #expect(layout.rows(compact: false).count == 1)
    }

    @Test func editDraftCancelSaveAndReload() {
        let rig = PowerRig()
        defer { rig.app.shutdown() }
        let layouts = rig.app.layouts
        var draft = layouts.panel
        draft.move(.telemetry, to: .timer)
        draft.add(.devices)
        draft.add(.devices)
        draft.add(.power)
        draft.resize(.devices)
        #expect(draft.isValid)
        #expect(draft.items.map(\.id) == [.telemetry, .timer, .devices])
        #expect(layouts.panel == WorkspaceLayout(.panel))
        #expect(WorkspaceLayouts(defaults: rig.defaults).panel == layouts.panel)
        draft = layouts.panel // Cancel.
        draft.hide(.timer)
        draft.move(.timer, to: .telemetry)
        layouts.save(draft)
        var dashboard = layouts.dashboard
        dashboard.add(.activity)
        dashboard.resize(.power)
        dashboard.move(.power, to: .activity)
        #expect(dashboard.items.map(\.id) == [.devices, .activity, .power])
        layouts.save(dashboard)
        let reopened = WorkspaceLayouts(defaults: rig.defaults)
        #expect(reopened.panel.items.map(\.id) == [.telemetry])
        #expect(reopened.dashboard == dashboard)
    }

    @Test func malformedOrMismatchedLayoutRestoresOnlyItsSurface() throws {
        let rig = PowerRig()
        defer { rig.app.shutdown() }
        let panel = WorkspaceLayout(.panel, preset: .development)
        rig.app.layouts.save(panel)
        let key = "caffeinate.layout.v1.dashboard"
        let duplicate = Data(#"{"surface":"dashboard","items":[{"id":"devices","fullWidth":false},{"id":"devices","fullWidth":true}]}"#.utf8)
        let unknown = Data(#"{"surface":"dashboard","items":[{"id":"unknown","fullWidth":true}]}"#.utf8)
        for input in [duplicate, unknown, try JSONEncoder().encode(panel), Data("{".utf8)] {
            rig.defaults.set(input, forKey: key)
            let reopened = WorkspaceLayouts(defaults: rig.defaults)
            #expect(reopened.panel == panel)
            #expect(reopened.dashboard == WorkspaceLayout(.dashboard))
        }
    }

    @Test func layoutsCannotChangePowerTimerVirtualScreenOrPeerConnection() {
        let rig = PowerRig()
        defer { rig.app.shutdown() }
        let app = rig.app
        rig.send(ac: true, locked: true)
        app.setDuration(.minutes(30))
        let expiry = app.expiresAt
        let held = rig.held
        let displayID = rig.keeper.activeDisplayID
        let peer = PairedPeer(id: UUID(), name: "Test phone", identityPublicKey: Data(repeating: 0, count: 32))
        app.connectedPeers = [peer]
        app.pairedPeers = [peer]
        for surface in WorkspaceLayout.Surface.allCases {
            for preset in WorkspaceLayout.Preset.allCases {
                var draft = WorkspaceLayout(surface, preset: preset)
                app.layouts.save(draft)
                for item in draft.items { draft.hide(item.id) }
                app.layouts.save(draft)
                #expect(app.awakeMode == .clamshellShield && app.expiresAt == expiry)
                #expect(rig.held == held && rig.writes.isEmpty && rig.lockRequests == 0)
                #expect(displayID != nil && rig.keeper.activeDisplayID == displayID)
                #expect(app.connectedPeers == [peer] && app.pairedPeers == [peer])
            }
        }
    }
}
