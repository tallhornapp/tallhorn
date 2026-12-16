import BSONCore
import Foundation

/// When agent writes on non-production connections need the native approval panel (MCP-20).
/// Production connections always confirm, whatever this says (MCP-04, D6, CONN-08).
public enum AgentConfirmationSetting: String, CaseIterable, Sendable, Codable {
    case always, onlyProduction, never
}

/// The connection facts the policy needs.
public struct ConnectionSafetyFlags: Hashable, Sendable {
    public var environment: ConnectionEnvironment
    public var isReadOnly: Bool
    public var agentLevel: AgentLevel

    public init(environment: ConnectionEnvironment = .none, isReadOnly: Bool = false, agentLevel: AgentLevel = .blocked)
    {
        self.environment = environment
        self.isReadOnly = isReadOnly
        self.agentLevel = agentLevel
    }

    public init(_ profile: ConnectionProfile) {
        self.init(environment: profile.environment, isReadOnly: profile.isReadOnly, agentLevel: profile.agentLevel)
    }

    public var isProduction: Bool { environment == .production }
}

/// What the confirmation UI (sheet, alert or the MCP approval panel) shows.
public struct ConfirmationSummary: Hashable, Sendable {
    /// "Update 12 documents", "Drop collection", …
    public var title: String
    /// The confirm button's label, a specific verb: "Delete", "Update", "Drop Collection", … (translated on its own;
    /// the title's first word isn't a verb in every language).
    public var confirmVerb: String
    public var database: String
    /// Nil for `dropDatabase`.
    public var namespace: MongoNamespace?
    /// The whole operation in shell syntax, single line. Never truncated: approvals show all they approve.
    public var operationText: String
    public var environment: ConnectionEnvironment
    /// "Production", "Staging", "Development"; nil when the connection has no environment.
    public var environmentLabel: String?
    public var affectedCount: Int64?
    /// Deletes, bulk updates, drops, renames and write stages: the confirm button is red and never the default.
    public var isDestructive: Bool
    public var actor: OperationActor
    /// `.warn` findings from `SafetyValidator` (empty filter, write stages) to show in the panel.
    public var warnings: [SafetyFinding]
    /// MCP-21: non-destructive agent inserts may offer "Allow this client for 15 min".
    public var allowsTemporaryGrant: Bool
}

/// Why an operation was refused.
public struct ConfirmationDenial: Hashable, Sendable {
    public enum Code: Hashable, Sendable {
        case readOnlyConnection, insufficientAgentLevel, unsafeOperation, tooManyAffectedDocuments
    }

    public var code: Code
    public var message: String
    /// The blocking findings, for `.unsafeOperation`.
    public var findings: [SafetyFinding]

    public init(code: Code, message: String, findings: [SafetyFinding] = []) {
        self.code = code
        self.message = message
        self.findings = findings
    }
}

public enum ConfirmationDecision: Hashable, Sendable {
    case allow
    case confirm(ConfirmationSummary)
    /// The user must type `typing` (the collection, database or index name) to proceed (EDT-06, AGG-03).
    case typedConfirm(ConfirmationSummary, typing: String)
    case deny(ConfirmationDenial)
}

/// Decides whether an operation runs, needs confirmation, or is refused. Pure; used by the UI and by
/// MCP's `PolicyEngine`, so users and agents share one policy and agents always get strictly less.
///
/// `decide` runs `SafetyValidator` first: a blocking finding denies, a warning forces at least a confirm.
///
/// | | read | single edit/insert | delete | bulk update/delete | drop/rename | `$out`/`$merge` run |
/// |---|---|---|---|---|---|---|
/// | read-only connection | allow | deny | deny | deny | deny | deny |
/// | user, non-production | allow | allow | confirm | confirm + count | confirm | confirm |
/// | user, production | allow | confirm | confirm (bulk: typed) | typed | typed | typed |
/// | agent < Read-write | reads need ≥ Read | deny | deny | deny | deny | deny |
/// | agent, production | allow | confirm | confirm | confirm | deny | confirm |
/// | agent, non-production | allow | per setting | per setting | per setting | deny | confirm |
///
/// Hiding or unhiding an index changes query plans at once but is reversible: users always confirm it (never typed),
/// and agents follow the single-write rules. A TTL index (`expireAfterSeconds`) deletes documents on its own, so it's
/// destructive: everyone confirms it, and users type the collection's name on production.
///
/// Agents never get a typed confirmation: the approval panel is Deny / Allow once (MCP-21).
public struct ConfirmationPolicy: Hashable, Sendable {
    public static let defaultAgentAffectedDocumentLimit: Int64 = 1_000
    public static let maxAgentAffectedDocumentLimit: Int64 = 100_000

    public var agentConfirmation: AgentConfirmationSetting
    /// MCP-25: agent updates/deletes affecting more documents than this are refused. Clamped to 1…100,000.
    public var agentAffectedDocumentLimit: Int64

    public init(
        agentConfirmation: AgentConfirmationSetting = .always,
        agentAffectedDocumentLimit: Int64 = Self.defaultAgentAffectedDocumentLimit
    ) {
        self.agentConfirmation = agentConfirmation
        self.agentAffectedDocumentLimit = min(max(agentAffectedDocumentLimit, 1), Self.maxAgentAffectedDocumentLimit)
    }

    /// - Parameter affectedCount: documents the operation will touch, from a count run first; nil if unknown.
    public func decide(
        _ operation: DatabaseOperation, connection: ConnectionSafetyFlags, actor: OperationActor,
        affectedCount: Int64? = nil
    ) -> ConfirmationDecision {
        if case .agent = actor, !operation.isWrite, connection.agentLevel < .read {
            return .deny(
                ConfirmationDenial(
                    code: .insufficientAgentLevel,
                    // Agent-facing text stays English with plain numbers (it goes to the agent and the audit log).
                    message: "Agents can't read data on this connection."))
        }
        let findings = SafetyValidator.validate(operation, actor: actor)
        let blocking = findings.filter { $0.severity == .block }
        if !blocking.isEmpty {
            return .deny(
                ConfirmationDenial(
                    code: .unsafeOperation, message: blocking.map(\.message).joined(separator: " "),
                    findings: blocking))
        }
        guard operation.isWrite else { return .allow }

        if connection.isReadOnly {
            return .deny(
                ConfirmationDenial(
                    code: .readOnlyConnection,
                    message: actor.isAgent
                        ? "This connection is read-only. Tallhorn doesn't send writes to it."
                        : String(
                            localized: "confirmationPolicy.thisConnectionIsRead",
                            defaultValue: "This connection is read-only. Tallhorn doesn't send writes to it.")))
        }

        let kind = WriteKind(operation)
        let warnings = findings.filter { $0.severity == .warn }
        let summary = Self.summary(
            operation, kind: kind, connection: connection, actor: actor, affectedCount: affectedCount,
            warnings: warnings)

        switch actor {
        case .agent:
            if connection.agentLevel < .readWrite {
                return .deny(
                    ConfirmationDenial(
                        code: .insufficientAgentLevel,
                        message: "Agents can only read on this connection."))
            }
            if kind.isFilterWrite, let affectedCount, affectedCount > agentAffectedDocumentLimit {
                return .deny(
                    ConfirmationDenial(
                        code: .tooManyAffectedDocuments,
                        message:
                            "This would affect \(affectedCount) documents; agents are limited to \(agentAffectedDocumentLimit) per call."
                    ))
            }
            // A pipeline that writes ($out, $merge) is always shown to the user, whatever the setting (MCP-31), and so
            // is a TTL index (the server deletes documents on its own).
            if connection.isProduction || agentConfirmation == .always
                || warnings.contains(where: { $0.code == .expiringIndex || $0.code == .writeStage })
            {
                return .confirm(summary)
            }
            return .allow
        case .user:
            // A TTL index deletes documents on its own, from the moment it's built: it asks like a delete, and on
            // production the collection's name is typed.
            let expires = warnings.contains { $0.code == .expiringIndex }
            if connection.isProduction {
                return kind.needsTypedConfirmationOnProduction || expires
                    ? .typedConfirm(summary, typing: kind.typedName(operation)) : .confirm(summary)
            }
            if kind.needsConfirmation || !warnings.isEmpty { return .confirm(summary) }
            return .allow
        }
    }

    /// What the confirmation UI shows for `operation` even when the policy would allow it without asking (a
    /// script's first write to a collection, QRY-10).
    public func summary(
        for operation: DatabaseOperation, connection: ConnectionSafetyFlags, actor: OperationActor,
        affectedCount: Int64? = nil
    ) -> ConfirmationSummary {
        Self.summary(
            operation, kind: WriteKind(operation), connection: connection, actor: actor, affectedCount: affectedCount,
            warnings: SafetyValidator.validate(operation, actor: actor).filter { $0.severity == .warn })
    }

    // MARK: - Classification

    enum WriteKind {
        case insert(count: Int)
        case updateOne, replace, updateMany, deleteOne, deleteMany
        case createIndex
        case dropIndex(String)
        case setIndexHidden(String, hidden: Bool)
        case dropCollection, dropDatabase
        case rename(MongoNamespace)
        case aggregateWrite

        init(_ operation: DatabaseOperation) {
            switch operation {
            case .insert(_, let documents): self = .insert(count: documents.count)
            case .update(_, _, _, let multi, _): self = multi ? .updateMany : .updateOne
            case .replace: self = .replace
            case .delete(_, _, let multi): self = multi ? .deleteMany : .deleteOne
            case .createIndex: self = .createIndex
            case .dropIndex(_, let name): self = .dropIndex(name)
            case .setIndexHidden(_, let name, let hidden): self = .setIndexHidden(name, hidden: hidden)
            case .dropCollection: self = .dropCollection
            case .dropDatabase: self = .dropDatabase
            case .renameCollection(_, let target, _): self = .rename(target)
            case .find, .aggregate, .count, .distinct: self = .aggregateWrite
            }
        }

        /// Writes a user makes on a non-production connection without being asked.
        var needsConfirmation: Bool {
            switch self {
            case .insert, .updateOne, .replace, .createIndex: false
            default: true
            }
        }

        var needsTypedConfirmationOnProduction: Bool {
            switch self {
            case .insert, .updateOne, .replace, .createIndex, .deleteOne, .setIndexHidden: false
            default: true
            }
        }

        var isFilterWrite: Bool {
            switch self {
            case .updateOne, .updateMany, .deleteOne, .deleteMany, .replace: true
            default: false
            }
        }

        var isDestructive: Bool {
            switch self {
            case .insert, .updateOne, .replace, .createIndex, .setIndexHidden: false
            default: true
            }
        }

        func typedName(_ operation: DatabaseOperation) -> String {
            switch self {
            case .dropIndex(let name) where name != "*": name
            case .dropDatabase: operation.database
            // What `$out`/`$merge` writes to, not the collection read from (QA F-M8-5).
            case .aggregateWrite:
                Self.writeTarget(of: operation) ?? operation.namespace?.collection ?? operation.database
            default: operation.namespace?.collection ?? operation.database
            }
        }

        /// The collection a pipeline's write stage writes to, always as `database.collection`: a collection named
        /// `archive.orders` and `orders` in the database `archive` would otherwise read the same.
        static func writeTarget(of operation: DatabaseOperation) -> String? {
            guard case .aggregate(let source, let pipeline, _) = operation,
                let target = SafetyValidator.writeStages(in: pipeline, database: source.database).last?.namespace
            else { return nil }
            return target.description
        }
    }

    // MARK: - Summary

    static func summary(
        _ operation: DatabaseOperation, kind: WriteKind, connection: ConnectionSafetyFlags, actor: OperationActor,
        affectedCount: Int64?, warnings: [SafetyFinding]
    ) -> ConfirmationSummary {
        ConfirmationSummary(
            title: title(kind, operation: operation, affectedCount: affectedCount), confirmVerb: confirmVerb(kind),
            database: operation.database, namespace: operation.namespace,
            operationText: actor.isAgent ? render(operation) : preview(operation), environment: connection.environment,
            environmentLabel: environmentLabel(connection.environment), affectedCount: affectedCount,
            isDestructive: kind.isDestructive || warnings.contains { $0.code == .expiringIndex }, actor: actor,
            warnings: warnings,
            allowsTemporaryGrant: actor.isAgent && { if case .insert = kind { true } else { false } }())
    }

    static func title(_ kind: WriteKind, operation: DatabaseOperation, affectedCount: Int64?) -> String {
        if case .update(_, _, _, _, true) = operation { return upsertTitle(kind, affectedCount: affectedCount) }
        switch kind {
        case .insert(let count):
            return count == 1
                ? String(localized: "confirmationPolicy.insert1Document", defaultValue: "Insert 1 document")
                : String(localized: "confirmationPolicy.insertDocuments", defaultValue: "Insert \(count) documents")
        case .updateOne:
            return String(localized: "confirmationPolicy.update1Document", defaultValue: "Update 1 document")
        case .replace:
            return String(localized: "confirmationPolicy.replace1Document", defaultValue: "Replace 1 document")
        case .deleteOne:
            return String(localized: "confirmationPolicy.delete1Document", defaultValue: "Delete 1 document")
        case .updateMany:
            guard let affectedCount else {
                return String(
                    localized: "confirmationPolicy.updateMatchingDocuments", defaultValue: "Update matching documents")
            }
            return affectedCount == 1
                ? String(localized: "confirmationPolicy.update1Document", defaultValue: "Update 1 document")
                : String(
                    localized: "confirmationPolicy.updateDocuments", defaultValue: "Update \(affectedCount) documents")
        case .deleteMany:
            guard let affectedCount else {
                return String(
                    localized: "confirmationPolicy.deleteMatchingDocuments", defaultValue: "Delete matching documents")
            }
            return affectedCount == 1
                ? String(localized: "confirmationPolicy.delete1Document", defaultValue: "Delete 1 document")
                : String(
                    localized: "confirmationPolicy.deleteDocuments", defaultValue: "Delete \(affectedCount) documents")
        case .createIndex: return String(localized: "confirmationPolicy.createIndex", defaultValue: "Create index")
        case .dropIndex(let name):
            // `dropIndex("*")` drops every index except `_id`.
            return name == "*"
                ? String(localized: "confirmationPolicy.dropAllIndexes", defaultValue: "Drop all indexes")
                : String(localized: "confirmationPolicy.dropIndex", defaultValue: "Drop index \(name)")
        case .setIndexHidden(let name, let hidden):
            return hidden
                ? String(localized: "confirmationPolicy.hideIndex", defaultValue: "Hide index \(name)")
                : String(localized: "confirmationPolicy.unhideIndex", defaultValue: "Unhide index \(name)")
        case .dropCollection:
            return String(
                localized: "confirmationPolicy.dropCollection",
                defaultValue: "Drop collection \(operation.namespace?.collection ?? "")")
        case .dropDatabase:
            return String(
                localized: "confirmationPolicy.dropDatabase", defaultValue: "Drop database \(operation.database)")
        case .rename(let target):
            return String(
                localized: "confirmationPolicy.renameCollectionTo",
                defaultValue: "Rename collection to \(target.collection)")
        case .aggregateWrite:
            let targets = SafetyValidator.writeStages(in: pipeline(of: operation), database: operation.database)
                .compactMap(\.namespace?.description)
            return targets.isEmpty
                ? String(
                    localized: "confirmationPolicy.runAggregationThatWrites",
                    defaultValue: "Run aggregation that writes")
                : String(
                    localized: "confirmationPolicy.runAggregationWritingTo",
                    defaultValue: "Run aggregation writing to \(targets.joined(separator: ", "))")
        }
    }

    /// An upsert may insert a document when nothing matches, so its headline says so rather than "Update 1 document".
    private static func upsertTitle(_ kind: WriteKind, affectedCount: Int64?) -> String {
        guard case .updateMany = kind else {
            return String(localized: "confirmationPolicy.upsert1Document", defaultValue: "Update or insert 1 document")
        }
        switch affectedCount {
        case nil:
            return String(
                localized: "confirmationPolicy.upsertMatchingDocuments",
                defaultValue: "Update matching documents, or insert 1")
        case 0?, 1?:
            return String(localized: "confirmationPolicy.upsert1Document", defaultValue: "Update or insert 1 document")
        case let count?:
            return String(
                localized: "confirmationPolicy.upsertDocuments", defaultValue: "Update \(count) documents, or insert 1")
        }
    }

    static func confirmVerb(_ kind: WriteKind) -> String {
        switch kind {
        case .insert: String(localized: "confirmationPolicy.confirmInsert", defaultValue: "Insert")
        case .updateOne, .updateMany: String(localized: "confirmationPolicy.confirmUpdate", defaultValue: "Update")
        case .replace: String(localized: "confirmationPolicy.confirmReplace", defaultValue: "Replace")
        case .deleteOne, .deleteMany: String(localized: "confirmationPolicy.confirmDelete", defaultValue: "Delete")
        case .createIndex: String(localized: "confirmationPolicy.confirmCreateIndex", defaultValue: "Create Index")
        case .dropIndex(let name):
            name == "*"
                ? String(localized: "confirmationPolicy.confirmDropIndexes", defaultValue: "Drop Indexes")
                : String(localized: "confirmationPolicy.confirmDropIndex", defaultValue: "Drop Index")
        case .setIndexHidden(_, let hidden):
            hidden
                ? String(localized: "confirmationPolicy.confirmHideIndex", defaultValue: "Hide Index")
                : String(localized: "confirmationPolicy.confirmUnhideIndex", defaultValue: "Unhide Index")
        case .dropCollection:
            String(localized: "confirmationPolicy.confirmDropCollection", defaultValue: "Drop Collection")
        case .dropDatabase: String(localized: "confirmationPolicy.confirmDropDatabase", defaultValue: "Drop Database")
        case .rename:
            String(localized: "confirmationPolicy.confirmRenameCollection", defaultValue: "Rename Collection")
        case .aggregateWrite:
            String(localized: "confirmationPolicy.confirmRunAggregation", defaultValue: "Run Aggregation")
        }
    }

    public static func environmentLabel(_ environment: ConnectionEnvironment) -> String? {
        switch environment {
        case .none: nil
        case .development: String(localized: "confirmationPolicy.development", defaultValue: "Development")
        case .staging: String(localized: "confirmationPolicy.staging", defaultValue: "Staging")
        case .production: String(localized: "confirmationPolicy.production", defaultValue: "Production")
        }
    }

    private static func pipeline(of operation: DatabaseOperation) -> [BSONDocument] {
        if case .aggregate(_, let pipeline, _) = operation { return pipeline }
        return []
    }

    /// How many of an insert's documents a user's confirmation shows.
    static let previewInsertLimit = 3
    /// The longest text a user's confirmation shows, in UTF-16 units: past it, the text is cut and says so.
    static let previewLengthLimit = 20_000

    /// What the user's own confirmation shows: `render`, except that a large insert shows its first documents and
    /// how many more, and any text is cut at `previewLengthLimit` (QA F-M11-5: a script's 150,000-document
    /// insertMany was rendered whole, megabytes and seconds before the sheet appeared). Agents' approvals always
    /// show the whole operation (MCP-21).
    public static func preview(_ operation: DatabaseOperation) -> String {
        var shown = operation
        var more = 0
        if case .insert(let namespace, let documents) = operation, documents.count > previewInsertLimit {
            shown = .insert(namespace, documents: Array(documents.prefix(previewInsertLimit)))
            more = documents.count - previewInsertLimit
        }
        // Rendered within a budget: a long operation costs about the limit to show, not its size.
        let text = render(shown, budget: previewLengthLimit)
        let units = text.utf16
        guard units.count > previewLengthLimit else {
            if more > 0, text.hasSuffix(" ])") { return String(text.dropLast(3)) + ", /* … \(more) more */ ])" }
            return text
        }
        // At a character boundary.
        let end = units.index(units.startIndex, offsetBy: previewLengthLimit)
        var cut = String(text[..<(end.samePosition(in: text) ?? text.index(before: end))]) + " /* … */"
        if more > 0 { cut += " /* \(more) more */" }
        // What an aggregation writes to is always shown whole: its write stage comes last.
        if case .aggregate(_, let pipeline, _) = operation, let last = pipeline.last,
            let stage = last.keys.first, ["$out", "$merge"].contains(stage)
        {
            let written = ShellSyntax.render(.document(last), style: .compact, budget: previewLengthLimit)
            if written.utf16.count <= previewLengthLimit { cut += ", " + written + " ])" }
        }
        return cut
    }

    /// A single-line mongosh rendering of the whole operation, e.g.
    /// `db.users.updateMany({ age: { $gt: 30 } }, { $set: { a: 1 } })`.
    public static func render(_ operation: DatabaseOperation) -> String { render(operation, budget: .max) }

    /// `render(operation)`, each part of it written only until it passes `budget` UTF-8 bytes (see
    /// `ShellSyntax.render(_:style:budget:)`).
    static func render(_ operation: DatabaseOperation, budget: Int) -> String {
        func doc(_ d: BSONDocument) -> String { ShellSyntax.render(.document(d), style: .compact, budget: budget) }
        func array(_ docs: [BSONDocument]) -> String {
            ShellSyntax.render(.array(BSONDocument(array: docs.map { .document($0) })), style: .compact, budget: budget)
        }
        let coll = operation.namespace.map { collectionExpression($0.collection) } ?? "db"
        switch operation {
        case .find(_, let filter, let projection, let sort):
            var text = "\(coll).find(\(doc(filter))\(projection.map { ", " + doc($0) } ?? ""))"
            if let sort { text += ".sort(\(doc(sort)))" }
            return text
        case .aggregate(_, let pipeline, _): return "\(coll).aggregate(\(array(pipeline)))"
        case .count(_, let filter): return "\(coll).countDocuments(\(doc(filter)))"
        case .distinct(_, let field, let filter):
            return "\(coll).distinct(\(ShellSyntax.quoted(field)), \(doc(filter)))"
        case .insert(_, let documents):
            return documents.count == 1
                ? "\(coll).insertOne(\(doc(documents[0])))" : "\(coll).insertMany(\(array(documents)))"
        case .update(_, let filter, let update, let multi, let upsert):
            let body =
                switch update {
                case .document(let d): doc(d)
                case .pipeline(let stages): array(stages)
                }
            let options = upsert ? ", { upsert: true }" : ""
            return "\(coll).\(multi ? "updateMany" : "updateOne")(\(doc(filter)), \(body)\(options))"
        case .delete(_, let filter, let multi):
            return "\(coll).\(multi ? "deleteMany" : "deleteOne")(\(doc(filter)))"
        case .replace(_, let filter, let replacement, let upsert):
            return "\(coll).replaceOne(\(doc(filter)), \(doc(replacement))\(upsert ? ", { upsert: true }" : ""))"
        case .createIndex(_, let keys, let options):
            return "\(coll).createIndex(\(doc(keys))\(options.map { ", " + doc($0) } ?? ""))"
        case .dropIndex(_, let name): return "\(coll).dropIndex(\(ShellSyntax.quoted(name)))"
        case .setIndexHidden(_, let name, let hidden):
            return "\(coll).\(hidden ? "hideIndex" : "unhideIndex")(\(ShellSyntax.quoted(name)))"
        case .dropCollection: return "\(coll).drop()"
        case .dropDatabase: return "db.dropDatabase()"
        case .renameCollection(_, let target, let dropTarget):
            return "\(coll).renameCollection(\(ShellSyntax.quoted(target.collection))\(dropTarget ? ", true" : ""))"
        }
    }

    private static func collectionExpression(_ name: String) -> String {
        let isIdentifier =
            name.first.map { $0.isLetter || $0 == "_" } == true
            && name.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "_" }
        return isIdentifier ? "db.\(name)" : "db.getCollection(\(ShellSyntax.quoted(name)))"
    }
}
