import BSONCore
import BisonDomain
import Foundation
import Observation
import SuiteCore

/// State and intents of a collection's Indexes view (IDX-01, IDX-02): the list with sizes and usage, the Create
/// Index form, and drop / hide / unhide. Every change goes through `WriteGate` (ConfirmationPolicy, CONN-17).
@Observable
public final class IndexesModel {
    public enum SortKey: String, CaseIterable, Hashable, Sendable {
        case name, size, usage

        public var title: String {
            switch self {
            case .name: String(localized: "common.name", defaultValue: "Name")
            case .size: String(localized: "indexes.size", defaultValue: "Size")
            case .usage: String(localized: "indexes.usage", defaultValue: "Usage")
            }
        }
    }

    public let namespace: MongoNamespace
    public private(set) var indexes: Loadable<[IndexInfo]> = .idle
    public var sortKey: SortKey = .name
    public var sortAscending = true
    /// Every change from this view goes through here.
    public let gate: WriteGate
    /// The open Create Index form, if any. A confirmation it asked for never outlives it: confirming after the form
    /// closed would create the index the user cancelled.
    public var draft: IndexDraft? {
        didSet {
            if oldValue != nil, draft == nil { gate.cancel() }
        }
    }
    /// Problems with the draft from the last `createIndex()`.
    public private(set) var draftIssues: [IndexDraftIssue] = []
    /// The Create Index form's text while it's edited as JSON; nil while it's edited as a form.
    public var draftJSON: String?
    /// Why `draftJSON` couldn't be turned back into a draft.
    public private(set) var draftJSONError: String?

    private let client: any DatabaseClient
    private var generation = 0
    /// The server-side time limit of index changes (the user's query setting).
    /// Follows Settings ▸ General.
    var maxTimeMS: Int32

    public init(
        namespace: MongoNamespace, client: any DatabaseClient,
        connection: ConnectionSafetyFlags = ConnectionSafetyFlags(), policy: ConfirmationPolicy = ConfirmationPolicy(),
        maxTimeMS: Int32 = FindQuery.defaultMaxTimeMS
    ) {
        self.namespace = namespace
        self.client = client
        self.gate = WriteGate(connection: connection, policy: policy)
        self.maxTimeMS = maxTimeMS
    }

    /// The loaded indexes in the chosen order.
    public var sortedIndexes: [IndexInfo] {
        Self.sorted(indexes.value ?? [], by: sortKey, ascending: sortAscending)
    }

    // MARK: Loading

    public func loadIfNeeded() async {
        guard case .idle = indexes else { return }
        await refresh()
    }

    /// Reloads the list. The current list stays visible while it loads.
    public func refresh() async {
        generation += 1
        let current = generation
        if indexes.value == nil { indexes = .loading(progress: nil) }
        do {
            let list = try await client.listIndexes(in: namespace)
            guard current == generation else { return }
            indexes = .loaded(list)
        } catch is CancellationError {
            // The section that asked went away before the list arrived (the driver then sends nothing): nothing went
            // wrong, and it loads again when the section is back.
            guard current == generation else { return }
            if indexes.value == nil { indexes = .idle }
        } catch {
            guard current == generation else { return }
            indexes = .failed(Problem.unexpected(error))
        }
    }

    // MARK: Create (IDX-02)

    /// Opens the form. A problem left from a drop or hide belongs to the list, not to this index.
    public func beginCreate(_ draft: IndexDraft = IndexDraft()) {
        self.draft = draft
        draftIssues = []
        draftJSON = nil
        draftJSONError = nil
        gate.problem = nil
    }

    /// Closes the form, with the confirmation it may be waiting for and the problem it showed.
    public func cancelCreate() {
        draft = nil
        draftIssues = []
        draftJSON = nil
        draftJSONError = nil
        gate.problem = nil
    }

    /// Switches the Create Index form between the form and JSON. Leaving JSON parses it back into the draft; when
    /// that fails the form stays in JSON with `draftJSONError` set, and this returns false.
    @discardableResult
    public func setDraftJSONMode(_ json: Bool) -> Bool {
        if json {
            // A TTL typed as something other than whole seconds would drop out of the JSON with its warning: it stays
            // in the form until it's fixed.
            let ttlIssues = draft?.validate().filter { $0.field == .ttl && draft?.expireAfterSeconds == nil } ?? []
            guard ttlIssues.isEmpty else {
                draftIssues = ttlIssues
                return false
            }
            draftJSON = (try? draft?.jsonText()) ?? "{ keys: {} }"
            draftJSONError = nil
            return true
        }
        guard let text = draftJSON else { return true }
        do {
            draft = try IndexDraft(json: text)
            draftJSON = nil
            draftJSONError = nil
            return true
        } catch {
            draftJSONError = error.message
            return false
        }
    }

    /// The form's Create button: applies pending JSON first, then creates the index. Invalid JSON creates nothing.
    @discardableResult
    public func submitDraft() async -> Bool {
        guard setDraftJSONMode(false) else { return false }
        return await createIndex()
    }

    /// Validates the open draft and creates the index (after confirmation where the policy asks for it). Returns
    /// true when it ran now and succeeded; the form closes and the list refreshes once it's created.
    @discardableResult
    public func createIndex() async -> Bool {
        guard let draft else { return false }
        let built: (keys: BSONDocument, options: BSONDocument)
        do {
            built = try draft.build()
        } catch {
            draftIssues = error.issues
            return false
        }
        draftIssues = []
        let namespace = namespace
        let operation = DatabaseOperation.createIndex(
            namespace, keys: built.keys, options: built.options.isEmpty ? nil : built.options)
        return await gate.request(operation) { [weak self] in
            guard let self else { return }
            // No time limit: a build takes as long as the collection needs, and an interrupted `createIndexes` fails
            // (or aborts the build) however far it got (QA review R4). Drops and hides keep the limit.
            _ = try await client.createIndex(
                keys: built.keys, options: built.options, in: namespace, maxTimeMS: Self.indexBuildTimeLimit)
            self.draft = nil
            await refresh()
        }
    }

    // MARK: Drop, hide, unhide (IDX-02)

    /// `maxTimeMS` for index builds: none.
    public static let indexBuildTimeLimit: Int32 = 0

    /// MongoDB requires the `_id` index; it can't be dropped or hidden.
    public func canModify(_ index: IndexInfo) -> Bool { index.name != "_id_" }

    /// Drops an index; always confirmed (typed on production).
    public func drop(_ index: IndexInfo) async {
        guard canModify(index) else {
            gate.problem = Self.idIndexProblem(
                String(localized: "indexes.theIdIndexCant", defaultValue: "The _id index can't be dropped"))
            return
        }
        let namespace = namespace
        await gate.request(.dropIndex(namespace, name: index.name)) { [weak self] in
            guard let self else { return }
            try await client.dropIndex(named: index.name, in: namespace, maxTimeMS: maxTimeMS)
            await refresh()
        }
    }

    /// Hides an index from the planner, or unhides it; confirmed, since plans change at once.
    public func setHidden(_ hidden: Bool, for index: IndexInfo) async {
        guard canModify(index) else {
            gate.problem = Self.idIndexProblem(
                String(localized: "indexes.theIdIndexCantBe", defaultValue: "The _id index can't be hidden"))
            return
        }
        guard index.isHidden != hidden else { return }
        let namespace = namespace
        await gate.request(.setIndexHidden(namespace, name: index.name, hidden: hidden)) { [weak self] in
            guard let self else { return }
            try await client.setIndexHidden(hidden, named: index.name, in: namespace, maxTimeMS: maxTimeMS)
            await refresh()
        }
    }

    private static func idIndexProblem(_ title: String) -> Problem {
        Problem(
            title: title,
            message: String(
                localized: "indexes.mongodbNeedsTheId", defaultValue: "MongoDB needs the _id index on every collection."
            ))
    }

    // MARK: Presentation helpers

    /// Name: A→Z with `_id_` first. Size and usage: smallest first when ascending; unknown values always last.
    nonisolated public static func sorted(_ indexes: [IndexInfo], by key: SortKey, ascending: Bool) -> [IndexInfo] {
        func ordered<T: Comparable>(_ lhs: T?, _ rhs: T?, tieBreak: Bool) -> Bool {
            switch (lhs, rhs) {
            case (let l?, let r?) where l != r: ascending ? l < r : l > r
            case (nil, _?): false
            case (_?, nil): true
            default: tieBreak
            }
        }
        return indexes.sorted { lhs, rhs in
            let byName = lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            switch key {
            case .name:
                if lhs.name == "_id_" || rhs.name == "_id_" { return lhs.name == "_id_" && rhs.name != "_id_" }
                return ascending ? byName : rhs.name.localizedStandardCompare(lhs.name) == .orderedAscending
            case .size: return ordered(lhs.sizeBytes, rhs.sizeBytes, tieBreak: byName)
            case .usage: return ordered(lhs.usageCount, rhs.usageCount, tieBreak: byName)
            }
        }
    }

    /// "12.3 MB", as the overviews write sizes (QA F-M9-1: "655 kB" here, "115 KB" there); "—" when unknown.
    nonisolated public static func sizeText(_ bytes: Int64?) -> String {
        guard let bytes else { return "—" }
        return ByteFormat.string(bytes)
    }

    /// "1,234 since 3 days ago" from `$indexStats`; "—" when the server doesn't report usage.
    nonisolated public static func usageText(_ index: IndexInfo, now: Date = Date(), locale: Locale = .current)
        -> String
    {
        guard let count = index.usageCount else { return "—" }
        let ops = count.formatted(.number.locale(locale))
        guard let since = index.usageSince else { return ops }
        // A new index counts from this moment, and the formatter writes that as "in 0 seconds".
        guard now.timeIntervalSince(since) >= 60 else {
            return String(localized: "indexes.sinceJustNow", defaultValue: "\(ops) since just now")
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = locale
        formatter.unitsStyle = .full
        let relative = formatter.localizedString(for: since, relativeTo: now)
        return String(localized: "indexes.since", defaultValue: "\(ops) since \(relative)")
    }

    /// Badges for the list: ["unique", "sparse", "partial", "TTL 1h", "hidden"].
    nonisolated public static func flags(_ index: IndexInfo) -> [String] {
        var flags: [String] = []
        if index.isUnique { flags.append(String(localized: "indexes.unique", defaultValue: "unique")) }
        if index.isSparse { flags.append(String(localized: "indexes.sparse", defaultValue: "sparse")) }
        if index.partialFilter != nil { flags.append(String(localized: "indexes.partial", defaultValue: "partial")) }
        if let ttl = index.expireAfterSeconds {
            flags.append(String(localized: "indexes.ttl", defaultValue: "TTL \(ttlText(ttl))"))
        }
        if index.isHidden { flags.append(String(localized: "indexes.hidden", defaultValue: "hidden")) }
        return flags
    }

    /// The largest whole unit: 86400 → "1d", 3600 → "1h", 90 → "90s", 0 → "0s".
    nonisolated public static func ttlText(_ seconds: Int64) -> String {
        let units: [(Int64, String)] = [(86_400, "d"), (3_600, "h"), (60, "m")]
        for (size, suffix) in units where seconds != 0 && seconds % size == 0 {
            return "\(seconds / size)\(suffix)"
        }
        return "\(seconds)s"
    }
}
