import Foundation

/// Explicit data from a local tool. The receiving Mac sets the timestamp.
/// A report replaces all values for the same source and ID.
struct AgentTaskReport: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable, CaseIterable {
        case running, waiting, succeeded, failed, cancelled

        var isActive: Bool { self == .running || self == .waiting }
    }

    let source: String
    let id: String
    let state: State
    let progress: Int?
    let title: String?
    let ttl: Int

    static func parse(_ args: [String]) throws -> Self {
        guard args.count >= 3, let state = State(rawValue: args[2]) else { throw AgentTaskError.arguments }
        var progress: Int?
        var title: String?
        var ttl: Int?
        var options = args.dropFirst(3).makeIterator()
        while let flag = options.next() {
            guard let value = options.next(), !value.hasPrefix("--") else { throw AgentTaskError.arguments }
            switch flag {
            case "--progress" where progress == nil:
                guard let number = Int(value) else { throw AgentTaskError.progress }
                progress = number
            case "--title" where title == nil:
                title = value
            case "--ttl" where ttl == nil:
                guard let seconds = Int(value) else { throw AgentTaskError.ttl }
                ttl = seconds
            default:
                throw AgentTaskError.arguments
            }
        }
        let report = Self(source: args[0], id: args[1], state: state, progress: progress,
                          title: title, ttl: ttl ?? 300)
        try report.validate()
        return report
    }

    static func validateIdentity(source: String, id: String) throws {
        func letterOrDigit(_ byte: UInt8) -> Bool {
            (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
        }
        for token in [source, id] {
            guard (1...64).contains(token.utf8.count), let first = token.utf8.first, letterOrDigit(first),
                  token.utf8.allSatisfy({ letterOrDigit($0) || $0 == 45 || $0 == 46 || $0 == 95 }) else {
                throw AgentTaskError.identity
            }
        }
    }

    /// The IPC endpoint accepts Codable requests independently of the CLI parser.
    func validate() throws {
        try Self.validateIdentity(source: source, id: id)
        if let progress, !(0...100).contains(progress) { throw AgentTaskError.progress }
        guard (15...86_400).contains(ttl) else { throw AgentTaskError.ttl }
        if let title {
            guard title.utf8.count <= 240, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  title.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
                throw AgentTaskError.title
            }
        }
    }
}

struct AgentTaskRecord: Codable, Equatable, Identifiable, Sendable {
    let report: AgentTaskReport
    let updatedAt: Date
    var stale: Bool

    // A colon cannot occur in either validated identifier.
    var id: String { "\(report.source):\(report.id)" }
}

enum AgentTaskError: LocalizedError, Equatable {
    case arguments, identity, progress, title, ttl, capacity, notFound

    var errorDescription: String? {
        switch self {
        case .arguments: String(localized: "Invalid task report. Run caff --help.")
        case .identity: String(localized: "Use 1–64 ASCII letters, digits, dots, hyphens or underscores for the source and ID. Start each with a letter or digit.")
        case .progress: String(localized: "Task progress must be an integer from 0 to 100.")
        case .title: String(localized: "Provide a nonempty task title of up to 240 UTF-8 bytes without control characters or line breaks.")
        case .ttl: String(localized: "Task lifetime must be 15–86400 seconds.")
        case .capacity: String(localized: "All 64 task slots are active. Finish or remove a task before adding another.")
        case .notFound: String(localized: "No task matches this source and ID.")
        }
    }
}
