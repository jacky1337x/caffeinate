import CaffeinateCore
import Foundation
import Observation

/// Lifetime of a work desktop is explicit. Reloading a profile never replays
/// an earlier connection, and an edit can't tear down a running desktop.
@MainActor
@Observable
final class WorkDisplayManager {
    private struct Mount {
        let profile: WorkDisplayProfile
        let handle: VirtualDisplayKeeper.Handle
        let token: UUID
        let deadline: ContinuousClock.Instant
        var online = false
        var placementAccepted = false
        var livePlacement: WorkDisplayProfile.Placement?
        var observed: WorkDisplayObservation?
    }

    private let driver: WorkDisplayDriver
    private var mounts: [UUID: Mount] = [:]
    private(set) var failures: [UUID: String] = [:]
    private(set) var saved: [WorkDisplayProfile] = []
    private(set) var revision = UUID()
    @ObservationIgnored var onChange: (() -> Void)?

    init(driver: WorkDisplayDriver = .live) { self.driver = driver }

    var displayIDs: Set<UInt32> { Set(mounts.values.map(\.handle.id)) }
    var mountedIDs: Set<UUID> { Set(mounts.keys) }
    var onlineCount: Int { mounts.values.filter(\.online).count }
    var profiles: [WorkDisplayProfile] {
        let current = saved.map { mounts[$0.id]?.profile ?? $0 }
        // Keep an explicit way to remove displays deleted by an external editor.
        let retained = mounts.values.map(\.profile).filter { profile in !saved.contains { $0.id == profile.id } }
        return current + retained.sorted { $0.serial < $1.serial }
    }

    func updateProfiles(_ profiles: [WorkDisplayProfile]) {
        guard profiles != saved else { return }
        failures = failures.filter { id, _ in
            guard let original = saved.first(where: { $0.id == id }) else { return false }
            return profiles.contains(original)
        }
        saved = profiles
        changed()
    }

    func state(of id: UUID) -> WorkDisplayStatus.State {
        if let mount = mounts[id] { return mount.online ? .online : .connecting }
        return failures[id] == nil ? .saved : .failed
    }

    func observed(_ id: UUID) -> WorkDisplayObservation? { mounts[id]?.observed }
    func placementAccepted(_ id: UUID) -> Bool { mounts[id]?.placementAccepted == true }
    func placement(_ profile: WorkDisplayProfile) -> WorkDisplayProfile.Placement {
        mounts[profile.id]?.livePlacement ?? profile.placement
    }

    /// An explicit arrangement is session-only. Never release a working desktop
    /// to switch between extending and mirroring.
    func arrange(_ id: UUID, as placement: WorkDisplayProfile.Placement, revision: UUID) throws {
        guard self.revision == revision, var mount = mounts[id], mount.online,
              driver.online(mount.handle.id, mount.profile.serial) else { throw WorkDisplayError.unavailable }
        var requested = mount.profile
        requested.placement = placement
        guard driver.configure(mount.handle.id, requested) else { throw WorkDisplayError.arrangementFailed }
        mount.livePlacement = placement
        mount.placementAccepted = true
        mount.observed = driver.observe(mount.handle.id)
        mounts[id] = mount
        changed()
    }

    func displayID(_ id: UUID) -> UInt32? {
        guard let mount = mounts[id], mount.online else { return nil }
        return mount.handle.id
    }
    func profile(forDisplayID id: UInt32) -> WorkDisplayProfile? {
        mounts.values.first { $0.handle.id == id }?.profile
    }

    func canMount(_ id: UUID) -> Bool {
        guard mounts.count < WorkDisplayProfile.capacity, mounts[id] == nil,
              let profile = saved.first(where: { $0.id == id }) else { return false }
        return !mounts.values.contains { $0.profile.serial == profile.serial }
    }

    @discardableResult
    func mount(_ id: UUID, now: ContinuousClock.Instant = .now) -> Bool {
        guard canMount(id), let profile = saved.first(where: { $0.id == id }),
              (try? WorkDisplayProfile.validate([profile])) != nil else { return false }
        let token = UUID()
        let handle = driver.create(profile) { [weak self] in
            Task { @MainActor in
                guard let self, self.mounts[id]?.token == token else { return }
                self.failed(id, String(localized: "The work display disconnected unexpectedly."))
            }
        }
        guard let handle, handle.id != 0, !displayIDs.contains(handle.id) else {
            failed(id, String(localized: "macOS could not create this display. Try a different mode."))
            return false
        }
        failures[id] = nil
        mounts[id] = Mount(profile: profile, handle: handle, token: token, deadline: now.advanced(by: .seconds(5)))
        refresh(id, now: now)
        if state(of: id) == .connecting { changed() }
        return mounts[id] != nil
    }

    /// Driven by the existing application tick, even if no screen callback arrives.
    func refresh(now: ContinuousClock.Instant = .now) {
        for id in mountedIDs { refresh(id, now: now) }
    }

    private func refresh(_ id: UUID, now: ContinuousClock.Instant) {
        guard var mount = mounts[id] else { return }
        let screen = mount.handle.id
        guard driver.online(screen, mount.profile.serial) else {
            if mount.online {
                failed(id, String(localized: "The work display disconnected unexpectedly."))
            } else if now >= mount.deadline {
                failed(id, String(localized: "The work display did not come online."))
            }
            return
        }
        let newlyOnline = !mount.online
        if newlyOnline {
            mount.placementAccepted = driver.configure(screen, mount.profile)
            mount.online = true
        }
        let observed = driver.observe(screen)
        guard newlyOnline || observed != mount.observed else { return }
        mount.observed = observed
        mounts[id] = mount
        changed()
    }

    /// The caller has checked the entire batch against one fresh sample.
    /// Power safety and termination always bypass the interactive confirmation.
    func release(_ ids: Set<UUID>) {
        guard !ids.isDisjoint(with: mountedIDs) else { return }
        for id in ids { mounts[id] = nil }
        changed()
    }

    private func failed(_ id: UUID, _ message: String) {
        mounts[id] = nil
        if saved.contains(where: { $0.id == id }) { failures[id] = message }
        changed()
    }

    private func changed() {
        revision = UUID()
        onChange?()
    }

    func needsRemovalWarning(_ ids: Set<UUID>, sample: SystemTelemetry, keeperID: UInt32?) -> Bool {
        guard !ids.isDisjoint(with: mountedIDs) else { return false }
        if sample.lidStateKnown && !sample.isClamshellClosed { return false }
        guard sample.displayListKnown else { return true }
        let remaining = Set(mounts.compactMap { id, mount in
            !ids.contains(id) && mount.online ? mount.handle.id : nil
        })
        // A stale display list after a release must not be counted as a fallback.
        return !sample.displays.contains { display in
            if display.isBuiltin { return false }
            if !display.isVirtual { return true }
            return display.id == keeperID || remaining.contains(display.id)
        }
    }

    func statuses(sample: SystemTelemetry, keeperID: UInt32?, allowMount: Bool, allowChanges: Bool) -> [WorkDisplayStatus] {
        profiles.map { profile in
            let id = profile.id
            return WorkDisplayStatus(
                id: id, name: profile.name, width: profile.outputWidth, height: profile.outputHeight,
                refreshRate: profile.refreshRate, hiDPI: profile.hiDPI, state: state(of: id),
                displayID: displayID(id), canMount: allowChanges && allowMount && canMount(id),
                canUnmount: allowChanges && state(of: id) == .online &&
                    !needsRemovalWarning([id], sample: sample, keeperID: keeperID)
            )
        }
    }
}
