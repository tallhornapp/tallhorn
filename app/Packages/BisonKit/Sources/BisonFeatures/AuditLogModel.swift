import BisonDomain
import Foundation
import MCPAudit
import MCPCore
import Observation
import SuiteCore

/// The Agent Activity window (MCP-41): every agent request, filterable, exportable as CSV.
@Observable
public final class AuditLogModel {
    public private(set) var records: Loadable<[AuditRecord]> = .idle
    public var clientFilter = ""
    public var connectionFilter: UUID?
    public var decisionFilter: Set<AuditDecision> = []
    public var selection: AuditRecord.ID?
    /// Why the last "Export CSV…" failed; nil after one succeeds.
    public private(set) var exportProblem: String?
    /// A failed purge (reload failures show in `records`).
    public private(set) var problem: Problem?
    /// Increments per reload so a slower, older reload can't overwrite a newer one.
    @ObservationIgnored private var generation = 0
    /// The open window's watch for agents' new requests (`followNewRecords`), which `recordsDidChange` wakes.
    @ObservationIgnored private var follower: (id: UUID, wake: AsyncStream<Void>.Continuation)?
    /// How long an open window waits between reloads while agents keep making requests.
    public static let refreshInterval: Duration = .milliseconds(500)

    /// How far back the list goes (the window's time filter).
    public enum Period: String, CaseIterable, Hashable, Sendable {
        case anyTime, lastHour, lastDay, lastWeek, lastMonth

        public var title: String {
            switch self {
            case .anyTime: String(localized: "auditLog.anyTime", defaultValue: "Any Time")
            case .lastHour: String(localized: "auditLog.lastHour", defaultValue: "Last Hour")
            case .lastDay: String(localized: "auditLog.last24Hours", defaultValue: "Last 24 Hours")
            case .lastWeek: String(localized: "auditLog.last7Days", defaultValue: "Last 7 Days")
            case .lastMonth: String(localized: "auditLog.last30Days", defaultValue: "Last 30 Days")
            }
        }

        func start(before now: Date) -> Date? {
            let hours: Double? =
                switch self {
                case .anyTime: nil
                case .lastHour: 1
                case .lastDay: 24
                case .lastWeek: 24 * 7
                case .lastMonth: 24 * 30
                }
            return hours.map { now.addingTimeInterval(-$0 * 3600) }
        }
    }

    public var period: Period = .anyTime

    /// Everything the list is filtered by; the window reloads whenever it changes (no Apply button).
    public struct Filters: Hashable, Sendable {
        public var client: String
        public var connection: UUID?
        public var decisions: Set<AuditDecision>
        public var period: Period
    }

    public var filters: Filters {
        Filters(client: clientFilter, connection: connectionFilter, decisions: decisionFilter, period: period)
    }

    /// Whether any filter narrows the list (the empty state says so).
    public var isFiltered: Bool {
        filters != Filters(client: "", connection: nil, decisions: [], period: .anyTime)
    }

    private let store: AuditStore
    private let connectionNames: () -> [(id: UUID, name: String)]
    private let now: () -> Date
    private let clock: any Clock<Duration>
    public static let pageLimit = 1_000

    /// - Parameter clock: paces reloads while agents keep making requests (`refreshInterval`).
    public init(
        store: AuditStore, connectionNames: @escaping () -> [(id: UUID, name: String)] = { [] },
        now: @escaping () -> Date = { Date() }, clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.store = store
        self.connectionNames = connectionNames
        self.now = now
        self.clock = clock
    }

    /// The connections the Connection filter offers, by name.
    public var connections: [(id: UUID, name: String)] { connectionNames() }

    /// A record's connection as the Connection column shows it: the connection's name when the id is one of the
    /// user's connections; otherwise the text the agent sent (a record of a refused call keeps whatever it named),
    /// marked unverified so it can't pass for a connection, or the id of a connection deleted since.
    public func connectionName(_ id: String?) -> String {
        guard let id else { return "—" }
        if let name = connectionNames().first(where: { $0.id.uuidString == id })?.name { return name }
        let shown = DisplayText.line(id, limit: 64)
        return String(localized: "auditLog.unverifiedConnection", defaultValue: "\(shown) (unverified)")
    }

    public var query: AuditQuery {
        AuditQuery(
            clientName: clientFilter.isEmpty ? nil : clientFilter, connectionID: connectionFilter?.uuidString,
            decisions: decisionFilter, from: period.start(before: now()), limit: Self.pageLimit)
    }

    /// Notes that new requests were recorded; an open window reloads (MCP-41).
    public func recordsDidChange() {
        follower?.wake.yield()
    }

    /// Reloads as agents make new requests, while the window is open (MCP-41): at once after a quiet spell, then at
    /// most once per `refreshInterval`, so a flood of calls updates the list steadily instead of postponing it.
    /// Returns when the calling task is cancelled (the window closed).
    public func followNewRecords() async {
        // Calls while a reload or the pause runs come down to one more reload.
        let (stream, wake) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        follower?.wake.finish()
        follower = (id, wake)
        defer { if follower?.id == id { follower = nil } }
        for await _ in stream {
            await reload()
            do { try await clock.sleep(for: Self.refreshInterval) } catch { return }
        }
    }

    /// Whether an open window follows new requests (tests).
    var isFollowingNewRecords: Bool { follower != nil }

    public func reload() async {
        generation += 1
        let current = generation
        // Keep showing the current rows while filters reload, so the table doesn't blank on every change.
        if records.value == nil { records = .loading(progress: nil) }
        let result: Loadable<[AuditRecord]>
        do {
            result = .loaded(try await store.records(matching: query))
        } catch {
            // A reload cancelled for a newer one (or a closed window) leaves the rows as they were.
            guard !(error is CancellationError), !Task.isCancelled else {
                if current == generation, records.value == nil { records = .idle }
                return
            }
            result = .failed(Problem.unexpected(error))
        }
        guard current == generation else { return }
        records = result
    }

    /// CSV of the filtered records (no row limit).
    public func csv() async throws -> String {
        var all = query
        all.limit = Int.max
        return try await store.exportCSV(matching: all)
    }

    /// Shows or hides one decision in the filter (the Decisions menu).
    public func setDecision(_ decision: AuditDecision, shown: Bool) {
        if shown {
            decisionFilter.insert(decision)
        } else {
            decisionFilter.remove(decision)
        }
    }

    /// "Export CSV…": writes the filtered records to `url` (from the save panel).
    public func exportCSV(to url: URL) async {
        do {
            try await csv().write(to: url, atomically: true, encoding: .utf8)
            exportProblem = nil
        } catch {
            exportProblem = String(
                localized: "auditLog.couldntExport", defaultValue: "Couldn't export: \(error.localizedDescription)")
        }
    }

    /// Drops records older than the retention period (default 90 days).
    public func purgeOld() async {
        do {
            _ = try await store.purge()
            problem = nil
        } catch {
            problem = Problem.unexpected(error)
        }
        await reload()
    }
}
