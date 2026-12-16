import BSONCore
import BisonDomain
import Foundation
import SuiteTestSupport
import Testing

private func d(_ document: BSONDocument) -> BSONValue { .document(document) }
private func a(_ values: BSONValue...) -> BSONValue { .array(BSONDocument(array: values)) }
private let ns = MongoNamespace(database: "shop", collection: "orders")
private let agent = OperationActor.agent(clientName: "Claude Code")

/// A decision reduced to what the matrix compares.
enum PolicyOutcome: Hashable, CustomStringConvertible {
    case allow, confirm
    case typed(String)
    case deny(ConfirmationDenial.Code)

    init(_ decision: ConfirmationDecision) {
        switch decision {
        case .allow: self = .allow
        case .confirm: self = .confirm
        case .typedConfirm(_, let typing): self = .typed(typing)
        case .deny(let denial): self = .deny(denial.code)
        }
    }

    var description: String {
        switch self {
        case .allow: "allow"
        case .confirm: "confirm"
        case .typed(let s): "typed(\(s))"
        case .deny(let code): "deny(\(code))"
        }
    }
}

/// Named operations for the matrix.
enum PolicyOp: String, CaseIterable, CustomStringConvertible {
    case find, count, distinct, aggregateRead, insertOne, insertMany, updateOne, updateMany, replace, deleteOne,
        deleteMany, createIndex, dropIndex, dropCollection, dropDatabase, rename, aggregateWrite

    var description: String { rawValue }

    var operation: DatabaseOperation {
        let filter: BSONDocument = ["status": "A"]
        switch self {
        case .find: return .find(ns, filter: filter)
        case .count: return .count(ns, filter: filter)
        case .distinct: return .distinct(ns, field: "status", filter: filter)
        case .aggregateRead: return .aggregate(ns, pipeline: [["$match": d(filter)]])
        case .insertOne: return .insert(ns, documents: [["a": 1]])
        case .insertMany: return .insert(ns, documents: [["a": 1], ["a": 2]])
        case .updateOne: return .update(ns, filter: filter, update: .document(["$set": d(["a": 1])]), multi: false)
        case .updateMany: return .update(ns, filter: filter, update: .document(["$set": d(["a": 1])]), multi: true)
        case .replace: return .replace(ns, filter: filter, replacement: ["a": 1])
        case .deleteOne: return .delete(ns, filter: filter, multi: false)
        case .deleteMany: return .delete(ns, filter: filter, multi: true)
        case .createIndex: return .createIndex(ns, keys: ["a": 1])
        case .dropIndex: return .dropIndex(ns, name: "a_1")
        case .dropCollection: return .dropCollection(ns)
        case .dropDatabase: return .dropDatabase("shop")
        case .rename: return .renameCollection(ns, to: MongoNamespace(database: "shop", collection: "old"))
        case .aggregateWrite: return .aggregate(ns, pipeline: [["$out": "report"]], writeStagesAllowed: true)
        }
    }

    var isRead: Bool { [.find, .count, .distinct, .aggregateRead].contains(self) }
    var isDropOrRename: Bool { [.dropIndex, .dropCollection, .dropDatabase, .rename].contains(self) }
}

// MARK: - The rule table, row by row

struct PolicyRow: CustomStringConvertible, Sendable {
    var op: String
    var actor: String
    var env: ConnectionEnvironment
    var readOnly: Bool
    var level: AgentLevel
    var setting: AgentConfirmationSetting
    var expected: String

    var description: String { "\(actor) \(op) env=\(env) ro=\(readOnly) level=\(level) setting=\(setting)" }
}

func row(
    _ op: PolicyOp, _ actor: String, env: ConnectionEnvironment = .development, readOnly: Bool = false,
    level: AgentLevel = .readWrite, setting: AgentConfirmationSetting = .always, _ expected: String
) -> PolicyRow {
    PolicyRow(
        op: op.rawValue, actor: actor, env: env, readOnly: readOnly, level: level, setting: setting,
        expected: expected)
}

let userRows: [PolicyRow] = [
    // Reads never confirm.
    row(.find, "user", env: .production, "allow"),
    row(.aggregateRead, "user", env: .production, readOnly: true, "allow"),
    // Non-production: single edits and inserts run; deletes, bulk writes, drops and write stages confirm.
    row(.insertOne, "user", "allow"),
    row(.insertMany, "user", "allow"),
    row(.updateOne, "user", "allow"),
    row(.replace, "user", "allow"),
    row(.createIndex, "user", "allow"),
    row(.deleteOne, "user", "confirm"),
    row(.deleteMany, "user", "confirm"),
    row(.updateMany, "user", "confirm"),
    row(.dropIndex, "user", "confirm"),
    row(.dropCollection, "user", "confirm"),
    row(.dropDatabase, "user", "confirm"),
    row(.rename, "user", "confirm"),
    row(.aggregateWrite, "user", "confirm"),
    // Production: every write confirms; bulk, destructive and drops need the typed name.
    row(.insertOne, "user", env: .production, "confirm"),
    row(.updateOne, "user", env: .production, "confirm"),
    row(.replace, "user", env: .production, "confirm"),
    row(.createIndex, "user", env: .production, "confirm"),
    row(.deleteOne, "user", env: .production, "confirm"),
    row(.deleteMany, "user", env: .production, "typed(orders)"),
    row(.updateMany, "user", env: .production, "typed(orders)"),
    row(.dropIndex, "user", env: .production, "typed(a_1)"),
    row(.dropCollection, "user", env: .production, "typed(orders)"),
    row(.dropDatabase, "user", env: .production, "typed(shop)"),
    row(.rename, "user", env: .production, "typed(orders)"),
    row(.aggregateWrite, "user", env: .production, "typed(shop.report)"),  // what $out writes (QA F-M8-5)
    // Read-only refuses every write.
    row(.insertOne, "user", readOnly: true, "deny(readOnlyConnection)"),
    row(.dropDatabase, "user", env: .production, readOnly: true, "deny(readOnlyConnection)"),
]

let agentRows: [PolicyRow] = [
    // Reads need at least Read.
    row(.find, "agent", level: .read, "allow"),
    row(.count, "agent", env: .production, level: .read, "allow"),
    row(.find, "agent", level: .showInApp, "deny(insufficientAgentLevel)"),
    row(.distinct, "agent", level: .blocked, "deny(insufficientAgentLevel)"),
    // Writes need Read-write.
    row(.insertOne, "agent", level: .read, "deny(insufficientAgentLevel)"),
    row(.updateOne, "agent", level: .showInApp, "deny(insufficientAgentLevel)"),
    // Per setting on non-production.
    row(.insertOne, "agent", setting: .always, "confirm"),
    row(.deleteMany, "agent", setting: .always, "confirm"),
    row(.insertOne, "agent", setting: .onlyProduction, "allow"),
    row(.deleteOne, "agent", setting: .onlyProduction, "allow"),
    row(.updateMany, "agent", setting: .never, "allow"),
    // A pipeline that writes is always shown to the user (MCP-31), whatever the setting.
    row(.aggregateWrite, "agent", setting: .never, "confirm"),
    row(.createIndex, "agent", setting: .always, "confirm"),
    // Production always confirms, whatever the setting — never typed (the panel is Deny / Allow once).
    row(.insertOne, "agent", env: .production, setting: .never, "confirm"),
    row(.deleteMany, "agent", env: .production, setting: .onlyProduction, "confirm"),
    row(.aggregateWrite, "agent", env: .production, setting: .never, "confirm"),
    // Drops and renames are never available to agents.
    row(.dropIndex, "agent", setting: .never, "deny(unsafeOperation)"),
    row(.dropCollection, "agent", "deny(unsafeOperation)"),
    row(.dropDatabase, "agent", env: .production, "deny(unsafeOperation)"),
    row(.rename, "agent", setting: .never, "deny(unsafeOperation)"),
    // Read-only refuses agents too.
    row(.insertOne, "agent", readOnly: true, setting: .never, "deny(readOnlyConnection)"),
]

@Test("user rule table", .spec("EDT-03", "EDT-05", "EDT-06", "AGG-03", "CONN-08", "CONN-17"), arguments: userRows)
func userRules(_ row: PolicyRow) {
    #expect(decide(row).description == row.expected)
}

@Test("agent rule table", .spec("MCP-04", "MCP-20", "MCP-31", "CONN-17"), arguments: agentRows)
func agentRules(_ row: PolicyRow) {
    #expect(decide(row).description == row.expected)
}

func decide(_ row: PolicyRow) -> PolicyOutcome {
    let policy = ConfirmationPolicy(agentConfirmation: row.setting)
    let flags = ConnectionSafetyFlags(environment: row.env, isReadOnly: row.readOnly, agentLevel: row.level)
    let op = PolicyOp(rawValue: row.op)!
    return PolicyOutcome(policy.decide(op.operation, connection: flags, actor: row.actor == "user" ? .user : agent))
}

// MARK: - Invariants over the full matrix

struct PolicyCell: CustomStringConvertible, Sendable {
    var op: String
    var env: ConnectionEnvironment
    var readOnly: Bool
    var level: AgentLevel
    var setting: AgentConfirmationSetting
    var description: String { "\(op) env=\(env) ro=\(readOnly) level=\(level) setting=\(setting)" }
}

let fullMatrix: [PolicyCell] = PolicyOp.allCases.flatMap { op in
    ConnectionEnvironment.allCases.flatMap { env in
        [false, true].flatMap { readOnly in
            AgentLevel.allCases.flatMap { level in
                AgentConfirmationSetting.allCases.map {
                    PolicyCell(op: op.rawValue, env: env, readOnly: readOnly, level: level, setting: $0)
                }
            }
        }
    }
}

@Test(
    "invariants hold for every operation × environment × read-only × agent level × setting",
    .spec("CONN-17", "MCP-04", "MCP-20", "EDT-06"), arguments: fullMatrix)
func matrixInvariants(_ cell: PolicyCell) {
    let op = PolicyOp(rawValue: cell.op)!
    let policy = ConfirmationPolicy(agentConfirmation: cell.setting)
    let flags = ConnectionSafetyFlags(environment: cell.env, isReadOnly: cell.readOnly, agentLevel: cell.level)
    let user = PolicyOutcome(policy.decide(op.operation, connection: flags, actor: .user))
    let bot = PolicyOutcome(policy.decide(op.operation, connection: flags, actor: agent))

    // Reads never need confirmation for the user, and never depend on read-only.
    if op.isRead { #expect(user == .allow) }
    // CONN-17: read-only refuses every write, for both actors.
    if cell.readOnly && !op.isRead {
        #expect(user == .deny(.readOnlyConnection))
        if cell.level == .readWrite && !op.isDropOrRename { #expect(bot == .deny(.readOnlyConnection)) }
        if case .deny = bot {} else { Issue.record("agent write allowed on read-only: \(bot)") }
    }
    // Agents never get more than the user: whatever the user is refused, the agent is refused too.
    // (With "Never", agents may skip a confirmation the user would see; that is the user's MCP-20 opt-in.)
    if case .deny = user { if case .deny = bot {} else { Issue.record("agent allowed what the user is denied") } }
    // Agents never see a typed confirmation, and never drop or rename.
    if case .typed = bot { Issue.record("agent got a typed confirmation") }
    if op.isDropOrRename { #expect(bot == .deny(.unsafeOperation)) }
    // Agent writes need Read-write; on production they always confirm (MCP-04, D6).
    if !op.isRead && !cell.readOnly && !op.isDropOrRename {
        if cell.level < .readWrite {
            #expect(bot == .deny(.insufficientAgentLevel))
        } else if cell.env == .production || cell.setting == .always || op == .aggregateWrite {
            // A pipeline that writes always asks (MCP-31), whatever the setting.
            #expect(bot == .confirm)
        } else {
            #expect(bot == .allow)
        }
    }
    // Production: every user write confirms (CONN-08).
    if cell.env == .production && !op.isRead && !cell.readOnly { #expect(user != .allow) }
}

// MARK: - Safety findings flow into decisions

@Test("blocking safety findings deny; warnings force a confirmation", .spec("MCP-30", "MCP-25", "EDT-06"))
func findingsDriveDecisions() {
    let policy = ConfirmationPolicy(agentConfirmation: .never)
    let dev = ConnectionSafetyFlags(environment: .development, agentLevel: .readWrite)

    let whereFind = DatabaseOperation.find(ns, filter: ["$where": "1"])
    #expect(policy.decide(whereFind, connection: dev, actor: .user) == .allow)
    guard case .deny(let denial) = policy.decide(whereFind, connection: dev, actor: agent) else {
        Issue.record("expected deny")
        return
    }
    #expect(denial.code == .unsafeOperation)
    #expect(denial.findings.map(\.code) == [.forbiddenOperator])
    #expect(denial.message.contains("$where"))

    // A single-document update with an empty filter is normally allowed, but the warning makes it confirm.
    let emptyUpdate = DatabaseOperation.update(ns, filter: [:], update: .document(["$set": d(["a": 1])]), multi: false)
    guard case .confirm(let summary) = policy.decide(emptyUpdate, connection: dev, actor: .user) else {
        Issue.record("expected confirm")
        return
    }
    #expect(summary.warnings.map(\.code) == [.emptyFilterWrite])
    #expect(PolicyOutcome(policy.decide(emptyUpdate, connection: dev, actor: agent)) == .deny(.unsafeOperation))

    // Preview (no flag) refuses write stages for users too (AGG-03).
    let preview = DatabaseOperation.aggregate(ns, pipeline: [["$merge": "t"]])
    #expect(PolicyOutcome(policy.decide(preview, connection: dev, actor: .user)) == .deny(.unsafeOperation))
}

@Test("agent bulk writes are capped by affected documents", .spec("MCP-25"))
func affectedDocumentCap() {
    let dev = ConnectionSafetyFlags(environment: .none, agentLevel: .readWrite)
    let deleteMany = DatabaseOperation.delete(ns, filter: ["a": 1], multi: true)
    let policy = ConfirmationPolicy(agentConfirmation: .never)
    #expect(policy.agentAffectedDocumentLimit == 1_000)
    #expect(policy.decide(deleteMany, connection: dev, actor: agent, affectedCount: 1_000) == .allow)
    guard case .deny(let denial) = policy.decide(deleteMany, connection: dev, actor: agent, affectedCount: 1_001)
    else {
        Issue.record("expected deny")
        return
    }
    #expect(denial.code == .tooManyAffectedDocuments)
    #expect(denial.message.contains("agents are limited"))
    // Users aren't capped.
    let userDecision = policy.decide(deleteMany, connection: dev, actor: .user, affectedCount: 1_000_000)
    #expect(PolicyOutcome(userDecision) == .confirm)
    // Inserts aren't filter writes.
    let insert = DatabaseOperation.insert(ns, documents: [["a": 1]])
    #expect(policy.decide(insert, connection: dev, actor: agent, affectedCount: 5_000) == .allow)
    // The limit is configurable up to 100k and clamped.
    #expect(ConfirmationPolicy(agentAffectedDocumentLimit: 500_000).agentAffectedDocumentLimit == 100_000)
    #expect(ConfirmationPolicy(agentAffectedDocumentLimit: 0).agentAffectedDocumentLimit == 1)
}

// MARK: - Summaries

private func summary(
    _ operation: DatabaseOperation, env: ConnectionEnvironment = .staging, actor: OperationActor = .user,
    count: Int64? = nil
) -> ConfirmationSummary? {
    let flags = ConnectionSafetyFlags(environment: env, agentLevel: .readWrite)
    switch ConfirmationPolicy().decide(operation, connection: flags, actor: actor, affectedCount: count) {
    case .confirm(let s), .typedConfirm(let s, _): return s
    default: return nil
    }
}

@Test("summaries name the verb, count, namespace, environment and operation", .spec("EDT-06", "MCP-21"))
func summaries() throws {
    let filter: BSONDocument = ["age": d(["$gt": 30])]
    let update = DatabaseOperation.update(ns, filter: filter, update: .document(["$set": d(["a": 1])]), multi: true)
    let s = try #require(summary(update, count: 12))
    #expect(s.title == "Update 12 documents")
    #expect(s.namespace == ns)
    #expect(s.database == "shop")
    #expect(s.environment == .staging)
    #expect(s.environmentLabel == "Staging")
    #expect(s.affectedCount == 12)
    #expect(s.isDestructive)
    #expect(s.actor == .user)
    #expect(s.operationText == "db.orders.updateMany({ age: { $gt: 30 } }, { $set: { a: 1 } })")
    #expect(!s.allowsTemporaryGrant)

    #expect(summary(update, count: 1)?.title == "Update 1 document")
    #expect(summary(update)?.title == "Update matching documents")
    let deleteMany = DatabaseOperation.delete(ns, filter: filter, multi: true)
    #expect(summary(deleteMany, count: 3)?.title == "Delete 3 documents")
    #expect(summary(deleteMany, count: 1)?.title == "Delete 1 document")
    #expect(summary(deleteMany)?.title == "Delete matching documents")
    #expect(summary(deleteMany)?.operationText == "db.orders.deleteMany({ age: { $gt: 30 } })")
}

@Test("every operation kind renders a title and a mongosh line")
func renderings() throws {
    let weird = MongoNamespace(database: "shop", collection: "order-items")
    let cases: [(DatabaseOperation, String, String)] = [
        (.insert(ns, documents: [["a": 1]]), "Insert 1 document", "db.orders.insertOne({ a: 1 })"),
        (
            .insert(weird, documents: [["a": 1], ["a": 2]]), "Insert 2 documents",
            #"db.getCollection("order-items").insertMany([ { a: 1 }, { a: 2 } ])"#
        ),
        (
            .update(ns, filter: ["_id": 1], update: .pipeline([["$set": d(["a": 1])]]), multi: false, upsert: true),
            "Update or insert 1 document",
            "db.orders.updateOne({ _id: 1 }, [ { $set: { a: 1 } } ], { upsert: true })"
        ),
        (
            .replace(ns, filter: ["_id": 1], replacement: ["b": 2]), "Replace 1 document",
            "db.orders.replaceOne({ _id: 1 }, { b: 2 })"
        ),
        (
            .replace(ns, filter: ["_id": 1], replacement: ["b": 2], upsert: true), "Replace 1 document",
            "db.orders.replaceOne({ _id: 1 }, { b: 2 }, { upsert: true })"
        ),
        (.delete(ns, filter: ["_id": 1], multi: false), "Delete 1 document", "db.orders.deleteOne({ _id: 1 })"),
        (.createIndex(ns, keys: ["a": 1]), "Create index", "db.orders.createIndex({ a: 1 })"),
        (
            .createIndex(ns, keys: ["a": 1], options: ["unique": true]), "Create index",
            "db.orders.createIndex({ a: 1 }, { unique: true })"
        ),
        (.dropIndex(ns, name: "a_1"), "Drop index a_1", #"db.orders.dropIndex("a_1")"#),
        (.dropCollection(ns), "Drop collection orders", "db.orders.drop()"),
        (.dropDatabase("shop"), "Drop database shop", "db.dropDatabase()"),
        (
            .renameCollection(ns, to: MongoNamespace(database: "shop", collection: "old")), "Rename collection to old",
            #"db.orders.renameCollection("old")"#
        ),
        (
            .renameCollection(ns, to: MongoNamespace(database: "shop", collection: "old"), dropTarget: true),
            "Rename collection to old", #"db.orders.renameCollection("old", true)"#
        ),
        (
            .aggregate(
                ns, pipeline: [["$merge": d(["into": d(["db": "dw", "coll": "facts"])])]], writeStagesAllowed: true),
            "Run aggregation writing to dw.facts",
            #"db.orders.aggregate([ { $merge: { into: { db: "dw", coll: "facts" } } } ])"#
        ),
        (
            .aggregate(ns, pipeline: [["$out": 1]], writeStagesAllowed: true), "Run aggregation that writes",
            "db.orders.aggregate([ { $out: 1 } ])"
        ),
    ]
    for (operation, title, text) in cases {
        let s = try #require(summary(operation, env: .production), "\(operation)")
        #expect(s.title == title)
        #expect(s.operationText == text)
        #expect(s.environmentLabel == "Production")
    }
    #expect(summary(.dropDatabase("shop"))?.namespace == nil)
}

@Test("the policy renders reads too, for the audit log and show_query")
func readRenderings() {
    // Reads are allowed, so exercise the renderer through an aggregate write sibling and direct checks.
    let flags = ConnectionSafetyFlags(environment: .development, agentLevel: .readWrite)
    for operation: DatabaseOperation in [
        .find(ns, filter: ["a": 1], projection: ["a": 1], sort: ["a": -1]), .count(ns, filter: [:]),
        .distinct(ns, field: "a", filter: [:]),
    ] {
        #expect(ConfirmationPolicy().decide(operation, connection: flags, actor: .user) == .allow)
        #expect(!ConfirmationPolicy.render(operation).isEmpty)
    }
    #expect(
        ConfirmationPolicy.render(.find(ns, filter: ["a": 1], projection: ["a": 1], sort: ["a": -1]))
            == "db.orders.find({ a: 1 }, { a: 1 }).sort({ a: -1 })")
    #expect(ConfirmationPolicy.render(.find(ns, filter: [:])) == "db.orders.find({})")
    #expect(ConfirmationPolicy.render(.count(ns, filter: ["a": 1])) == "db.orders.countDocuments({ a: 1 })")
    #expect(ConfirmationPolicy.render(.distinct(ns, field: "a.b", filter: [:])) == #"db.orders.distinct("a.b", {})"#)
}

@Test("environment labels, long operations and agent grants")
func summaryDetails() throws {
    #expect(ConfirmationPolicy.environmentLabel(.none) == nil)
    #expect(ConfirmationPolicy.environmentLabel(.development) == "Development")
    let big = (0..<100).map { i -> BSONDocument in
        ["text": .string(String(repeating: "x", count: 50)), "i": .int32(Int32(i))]
    }
    let insert = DatabaseOperation.insert(ns, documents: big)
    let s = try #require(summary(insert, env: .none, actor: agent))
    // The whole operation, never cut: an approval must show everything it approves (MCP-21).
    #expect(s.operationText == ConfirmationPolicy.render(insert))
    #expect(s.operationText.count > 2_000)
    #expect(s.allowsTemporaryGrant)
    #expect(!s.isDestructive)
    #expect(s.environmentLabel == nil)
    let delete = try #require(summary(.delete(ns, filter: ["a": 1], multi: false), actor: agent))
    #expect(!delete.allowsTemporaryGrant)
}

@Test("flags can be built from a saved connection", .spec("CONN-08", "CONN-17"))
func flagsFromProfile() {
    let profile = ConnectionProfile(
        name: "Prod", uri: "mongodb://h", environment: .production, isReadOnly: true, agentLevel: .read)
    let flags = ConnectionSafetyFlags(profile)
    #expect(flags.isProduction && flags.isReadOnly && flags.agentLevel == .read)
    #expect(!ConnectionSafetyFlags().isProduction)
}

@Test("hiding or unhiding an index is a reversible write: users confirm, never typed", .spec("IDX-02"))
func indexVisibilityPolicy() throws {
    let hide = DatabaseOperation.setIndexHidden(ns, name: "a_1", hidden: true)
    let unhide = DatabaseOperation.setIndexHidden(ns, name: "a_1", hidden: false)
    #expect(hide.isWrite && !hide.isDropOrRename && hide.namespace == ns && hide.database == "shop")
    #expect(SafetyValidator.forbiddenOperatorPaths(in: hide).isEmpty)
    let policy = ConfirmationPolicy()
    for env in [ConnectionEnvironment.none, .production] {
        guard case .confirm(let summary) = policy.decide(hide, connection: .init(environment: env), actor: .user) else {
            Issue.record("expected a plain confirmation on \(env)")
            continue
        }
        #expect(summary.title == "Hide index a_1" && !summary.isDestructive)
        #expect(summary.operationText == #"db.orders.hideIndex("a_1")"#)
    }
    guard case .confirm(let summary) = policy.decide(unhide, connection: .init(), actor: .user) else {
        Issue.record("expected a confirmation")
        return
    }
    #expect(summary.title == "Unhide index a_1")
    #expect(summary.operationText == #"db.orders.unhideIndex("a_1")"#)
    #expect(
        PolicyOutcome(policy.decide(hide, connection: .init(isReadOnly: true), actor: .user))
            == .deny(.readOnlyConnection))
    #expect(
        PolicyOutcome(policy.decide(hide, connection: .init(agentLevel: .read), actor: agent))
            == .deny(.insufficientAgentLevel))
}

@Test(
    "TTL indexes delete documents, so everyone confirms them with the warning; production types the name",
    .spec("QRY-10", "IDX-01", "IDX-02"))
func ttlIndexesWarn() throws {
    let policy = ConfirmationPolicy(agentConfirmation: .never)
    let dev = ConnectionSafetyFlags(environment: .development, agentLevel: .readWrite)
    let ttl = DatabaseOperation.createIndex(ns, keys: ["at": 1], options: ["expireAfterSeconds": 3600])
    #expect(SafetyValidator.validate(ttl, actor: .user).map(\.code) == [.expiringIndex])
    guard case .confirm(let asked) = policy.decide(ttl, connection: dev, actor: .user) else {
        Issue.record("a user's TTL index asks first")
        return
    }
    #expect(asked.isDestructive && asked.warnings.map(\.code) == [.expiringIndex])
    for environment in [ConnectionEnvironment.none, .staging] {
        let flags = ConnectionSafetyFlags(environment: environment)
        #expect(PolicyOutcome(policy.decide(ttl, connection: flags, actor: .user)) == .confirm)
    }
    let production = ConnectionSafetyFlags(environment: .production)
    #expect(PolicyOutcome(policy.decide(ttl, connection: production, actor: .user)) == .typed("orders"))
    #expect(PolicyOutcome(policy.decide(ttl, connection: dev, actor: agent)) == .confirm)
    let zero = DatabaseOperation.createIndex(ns, keys: ["at": 1], options: ["expireAfterSeconds": 0])
    #expect(PolicyOutcome(policy.decide(zero, connection: dev, actor: .user)) == .confirm)
    let plain = DatabaseOperation.createIndex(ns, keys: ["at": 1], options: ["unique": true])
    #expect(SafetyValidator.validate(plain, actor: agent).isEmpty)
    #expect(policy.decide(plain, connection: dev, actor: agent) == .allow)

    // Asked anyway (a script's first write), the summary carries the warning.
    let summary = policy.summary(for: ttl, connection: dev, actor: .user)
    #expect(summary.title == "Create index" && summary.warnings.map(\.code) == [.expiringIndex])
}

@Test("dropIndex(\"*\") reads as dropping every index", .spec("QRY-10"))
func dropAllIndexes() {
    let production = ConnectionSafetyFlags(environment: .production)
    let all = DatabaseOperation.dropIndex(ns, name: "*")
    guard
        case .typedConfirm(let summary, let typing) = ConfirmationPolicy().decide(
            all, connection: production, actor: .user)
    else {
        Issue.record("expected typed confirmation")
        return
    }
    #expect(summary.title == "Drop all indexes")
    #expect(typing == "orders")
    let one = DatabaseOperation.dropIndex(ns, name: "by_status")
    #expect(
        PolicyOutcome(ConfirmationPolicy().decide(one, connection: production, actor: .user)) == .typed("by_status"))
}

@Test(
    "the confirm button names the action, never the first word of a translated title", .spec("EDT-05", "EDT-06"))
func confirmVerbs() {
    let other = MongoNamespace(database: "shop", collection: "old")
    let cases: [(DatabaseOperation, String)] = [
        (.insert(ns, documents: [["a": 1], ["a": 2]]), "Insert"),
        (.update(ns, filter: ["_id": 1], update: .document(["$set": d(["a": 1])]), multi: false), "Update"),
        (.update(ns, filter: ["a": 1], update: .document(["$set": d(["a": 2])]), multi: true), "Update"),
        (.replace(ns, filter: ["_id": 1], replacement: ["b": 2]), "Replace"),
        (.delete(ns, filter: ["_id": 1], multi: false), "Delete"),
        (.delete(ns, filter: ["a": 1], multi: true), "Delete"),
        (.createIndex(ns, keys: ["a": 1]), "Create Index"),
        (.dropIndex(ns, name: "a_1"), "Drop Index"),
        (.dropIndex(ns, name: "*"), "Drop Indexes"),
        (.setIndexHidden(ns, name: "a_1", hidden: true), "Hide Index"),
        (.setIndexHidden(ns, name: "a_1", hidden: false), "Unhide Index"),
        (.dropCollection(ns), "Drop Collection"),
        (.dropDatabase("shop"), "Drop Database"),
        (.renameCollection(ns, to: other), "Rename Collection"),
        (.aggregate(ns, pipeline: [["$out": "x"]], writeStagesAllowed: true), "Run Aggregation"),
    ]
    let flags = ConnectionSafetyFlags(environment: .production)
    for (operation, verb) in cases {
        let summary = ConfirmationPolicy().summary(for: operation, connection: flags, actor: .user, affectedCount: 2)
        #expect(summary.confirmVerb == verb, "\(operation)")
    }
}

@Test(
    "a pipeline that writes always asks an agent's user, whatever the confirmation setting", .spec("MCP-31", "MCP-20"))
func agentWriteStagesAlwaysConfirm() {
    let writes = DatabaseOperation.aggregate(ns, pipeline: [["$out": "summary"]], writeStagesAllowed: true)
    let dev = ConnectionSafetyFlags(environment: .none, agentLevel: .readWrite)
    for setting in AgentConfirmationSetting.allCases {
        let decision = ConfirmationPolicy(agentConfirmation: setting).decide(writes, connection: dev, actor: agent)
        #expect(PolicyOutcome(decision) == .confirm, "\(setting)")
    }
    // An ordinary insert still follows the setting.
    let insert = DatabaseOperation.insert(ns, documents: [["a": 1]])
    #expect(
        PolicyOutcome(ConfirmationPolicy(agentConfirmation: .never).decide(insert, connection: dev, actor: agent))
            == .allow)
}

@Test("an upsert's headline says it may insert a document", .spec("MCP-21", "EDT-05"))
func upsertHeadlines() {
    let flags = ConnectionSafetyFlags(environment: .none, agentLevel: .readWrite)
    func title(multi: Bool, upsert: Bool, count: Int64?) -> String {
        let update = DatabaseOperation.update(
            ns, filter: ["a": 1], update: .document(["$set": d(["b": 2])]), multi: multi, upsert: upsert)
        return ConfirmationPolicy().summary(for: update, connection: flags, actor: agent, affectedCount: count).title
    }
    #expect(title(multi: false, upsert: true, count: 0) == "Update or insert 1 document")
    #expect(title(multi: false, upsert: true, count: 1) == "Update or insert 1 document")
    #expect(title(multi: true, upsert: true, count: 0) == "Update or insert 1 document")
    #expect(title(multi: true, upsert: true, count: 5) == "Update 5 documents, or insert 1")
    #expect(title(multi: true, upsert: true, count: nil) == "Update matching documents, or insert 1")
    #expect(title(multi: false, upsert: false, count: 1) == "Update 1 document")
    let summary = ConfirmationPolicy().summary(
        for: .update(ns, filter: ["a": 1], update: .document(["$set": d(["b": 2])]), multi: false, upsert: true),
        connection: flags, actor: agent)
    #expect(summary.confirmVerb == "Update")
}

// QA F-M8-5: production asked to type the collection read from, not the one $out replaces.
@Test("a pipeline's typed confirmation names what it writes to, with its database when it's another", .spec("AGG-03"))
func aggregateTypedTarget() {
    let ns = MongoNamespace(database: "shop", collection: "orders")
    let production = ConnectionSafetyFlags(environment: .production)
    func typed(_ pipeline: [BSONDocument]) -> String? {
        let decision = ConfirmationPolicy().decide(
            .aggregate(ns, pipeline: pipeline, writeStagesAllowed: true), connection: production, actor: .user)
        if case .typedConfirm(_, let typing) = decision { return typing }
        return nil
    }
    #expect(typed([["$merge": ["into": ["db": "archive", "coll": "orders"]]]]) == "archive.orders")
    // Always qualified: a same-database collection named "archive.orders" reads differently from the one above.
    #expect(typed([["$match": [:]], ["$out": "report"]]) == "shop.report")
    #expect(typed([["$merge": "archive.orders"]]) == "shop.archive.orders")
}

// QA F-M11-5: confirming a script's insertMany of 150,000 documents first rendered all of them into the sheet.
@Test(
    "the user's confirmation shows a large insert's first documents and how many more; agents' approvals show all",
    .spec("QRY-10", "MCP-21"))
func previewedWritesAreCapped() throws {
    let ns = MongoNamespace(database: "shop", collection: "orders")
    let documents = (0..<150_000).map { ["i": BSONValue.int32(Int32($0))] as BSONDocument }
    let insert = DatabaseOperation.insert(ns, documents: documents)
    #expect(
        ConfirmationPolicy.preview(insert)
            == "db.orders.insertMany([ { i: 0 }, { i: 1 }, { i: 2 }, /* … 149997 more */ ])")
    let few = DatabaseOperation.insert(ns, documents: Array(documents.prefix(2)))
    #expect(ConfirmationPolicy.preview(few) == ConfirmationPolicy.render(few))
    let user = try #require(summary(insert, env: .production, actor: .user))
    #expect(user.operationText.hasSuffix("/* … 149997 more */ ])"))
    let huge = ["$in": BSONValue.array(BSONDocument(array: (0..<20_000).map { .int32(Int32($0)) }))] as BSONDocument
    let capped = ConfirmationPolicy.preview(.count(ns, filter: ["i": .document(huge)]))
    #expect(capped.utf16.count <= 20_000 + " /* … */".utf16.count && capped.hasSuffix(" /* … */"))
    // A few huge documents are cut too, and only about the limit is rendered.
    let big = ["blob": BSONValue.string(String(repeating: "x", count: 5_000_000))] as BSONDocument
    let bulky = ConfirmationPolicy.preview(.insert(ns, documents: [big, big, big, big]))
    #expect(bulky.utf16.count < 20_100 && bulky.hasSuffix(" /* … */ /* 1 more */"))
    // A long pipeline keeps its write stage whole: it's what the run writes to.
    let merge = ["$merge": ["into": ["db": "archive", "coll": "orders"]]] as BSONDocument
    let longPipeline = ConfirmationPolicy.preview(
        .aggregate(ns, pipeline: [["$match": ["i": .document(huge)]], merge], writeStagesAllowed: true))
    #expect(longPipeline.hasSuffix(" /* … */, { $merge: { into: { db: \"archive\", coll: \"orders\" } } } ])"))
    // An agent's approval shows everything it approves.
    let agentInsert = DatabaseOperation.insert(ns, documents: Array(documents.prefix(10)))
    #expect(
        try #require(summary(agentInsert, env: .none, actor: agent)).operationText
            == ConfirmationPolicy.render(agentInsert))
}
