import Foundation
import Observation

/// In-memory status for this app session. Expiration marks the last report
/// as historical. It cannot establish that the underlying job has failed.
@MainActor
@Observable
final class AgentTaskStore {
    static let capacity = 64
    private(set) var records: [AgentTaskRecord] = []
    @ObservationIgnored var onProgress: ((AgentTaskRecord) -> Void)?
    @ObservationIgnored var onChange: ((AgentTaskRecord) -> Void)?

    @discardableResult
    func submit(_ report: AgentTaskReport, now: Date = Date()) throws -> AgentTaskRecord {
        try report.validate()
        expire(now: now)
        let record = AgentTaskRecord(report: report, updatedAt: now, stale: false)
        var notify = true
        var changedProgress = false
        if let index = records.firstIndex(where: { $0.id == record.id }) {
            let previous = records.remove(at: index)
            notify = previous.stale || previous.report.state != report.state
            changedProgress = report.progress != nil && previous.report.progress != report.progress
        } else if records.count == Self.capacity {
            guard let index = records.lastIndex(where: { !$0.report.state.isActive })
                ?? records.lastIndex(where: { $0.stale }) else { throw AgentTaskError.capacity }
            records.remove(at: index)
        }
        records.insert(record, at: 0)
        if notify { onChange?(record) }
        else if changedProgress { onProgress?(record) }
        return record
    }

    func expire(now: Date = Date()) {
        var changes: [AgentTaskRecord] = []
        for index in records.indices {
            let record = records[index]
            guard !record.stale, record.report.state.isActive else { continue }
            let age = now.timeIntervalSince(record.updatedAt)
            // A wall-clock rollback also makes the age of a report uncertain.
            guard age < 0 || age >= Double(record.report.ttl) else { continue }
            records[index].stale = true
            changes.append(records[index])
        }
        for record in changes { onChange?(record) }
    }

    func remove(source: String, id: String) throws {
        try AgentTaskReport.validateIdentity(source: source, id: id)
        guard let index = records.firstIndex(where: { $0.report.source == source && $0.report.id == id }) else {
            throw AgentTaskError.notFound
        }
        records.remove(at: index)
    }

    func clear() { records.removeAll() }
}
