import Foundation
import CaffeinateCore

/// The local interface accepts a closed set of operations, never arbitrary
/// scripts, executable paths, administrator settings or credentials.
struct ControlRequest: Codable, Sendable {
    enum Action: String, Codable, Sendable {
        case status, explain, reload, awake, cancel, lock
        case displays, mountDisplay, unmountDisplay
        case monitor, taskList, taskReport, taskRemove

        var monitoring: Bool { self == .monitor || self == .taskList || self == .taskReport || self == .taskRemove }

        var changesDisplay: Bool { self == .mountDisplay || self == .unmountDisplay }
    }
    let action: Action
    var minutes: Int? = nil
    var fromMCP: Bool? = nil
    var profileID: UUID? = nil
    var displayRevision: UUID? = nil
    var report: AgentTaskReport? = nil
    var taskSource: String? = nil
    var taskID: String? = nil

    static func validMinutes(_ minutes: Int) -> Bool {
        minutes > 0 && Double(minutes) * 60 < Date.distantFuture.timeIntervalSinceNow
    }
}

struct ControlReply: Codable, Sendable {
    let ok: Bool
    let result: String
    var status: LocalStatus? = nil
    var workDisplays: [WorkDisplayStatus]? = nil
    var workDisplayRevision: UUID? = nil
    var tasks: [AgentTaskRecord]? = nil
    var monitoring: MonitoringSummary? = nil

    func encoded() -> Data {
        (try? JSONEncoder().encode(self)) ?? Data(#"{"ok":false,"result":"encodingFailed"}"#.utf8)
    }
}

struct LocalStatus: Codable, Sendable {
    let observedAt: Date
    let revision: String?
    let configurationValid: Bool
    let configurationStale: Bool
    let source: String
    let mode: AwakeMode
    let configuredMode: AwakeMode?
    let strategy: ClamshellStrategy
    let expiresAt: Date?
    let locked: Bool?
    let lockPending: Bool
    let acPower: Bool?
    let lidClosed: Bool?
    let externalDisplays: Int?
    let virtualDisplay: String
    let systemSleepDisabled: Bool?
    let sleepChangePending: Bool
    let sleepChangeFailed: Bool
    let resources: [String: Resource]
    enum Owner: String, Codable, Sendable { case application, service }
    var owner: Owner? = nil
    var trustUnavailable: Bool? = nil
    var revocationPending: Bool? = nil
    var previousExitInterrupted: Bool? = nil
    var sleepRestorePending: Bool? = nil
    var matchedRuleIDs: [String] = []
    var ruleSources: [String: String] = [:]
    var explanation: [String: String]? = nil
    struct Resource: Codable, Sendable {
        let requested: Bool
        let active: Bool?
        let reason: String
    }
}
