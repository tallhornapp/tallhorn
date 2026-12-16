import BSONCore
import Foundation

/// Who asked for an operation. Agents always get strictly less power than the user (SPEC §6).
///
/// Named `OperationActor` rather than `Actor` so it doesn't shadow Swift's `Actor` protocol.
public enum OperationActor: Hashable, Sendable {
    case user
    /// An AI agent over MCP. `clientName` is self-reported by the client, so it's display-only.
    case agent(clientName: String)

    public var isAgent: Bool {
        if case .agent = self { return true }
        return false
    }
}

/// The second argument of an update: a classic update document (`{ $set: … }`) or an update pipeline.
public enum UpdateSpec: Hashable, Sendable {
    case document(BSONDocument)
    case pipeline([BSONDocument])
}

/// One operation Bison is about to send, from the UI or from an MCP tool. The single input to
/// `SafetyValidator` and `ConfirmationPolicy`, so both surfaces share one policy.
public enum DatabaseOperation: Hashable, Sendable {
    case find(MongoNamespace, filter: BSONDocument, projection: BSONDocument? = nil, sort: BSONDocument? = nil)
    /// `writeStagesAllowed` is the dedicated flag for a full run with `$out`/`$merge`: the UI's "Run"
    /// (not the preview, AGG-03) and the agent's `run_aggregate_write` tool (MCP-31). Everywhere else
    /// a write stage is refused.
    case aggregate(MongoNamespace, pipeline: [BSONDocument], writeStagesAllowed: Bool = false)
    case count(MongoNamespace, filter: BSONDocument)
    case distinct(MongoNamespace, field: String, filter: BSONDocument)
    case insert(MongoNamespace, documents: [BSONDocument])
    case update(MongoNamespace, filter: BSONDocument, update: UpdateSpec, multi: Bool, upsert: Bool = false)
    case delete(MongoNamespace, filter: BSONDocument, multi: Bool)
    case replace(MongoNamespace, filter: BSONDocument, replacement: BSONDocument, upsert: Bool = false)
    case createIndex(MongoNamespace, keys: BSONDocument, options: BSONDocument? = nil)
    case dropIndex(MongoNamespace, name: String)
    /// Hides an index from the planner or unhides it (`collMod`, IDX-02). Reversible, but it changes plans at once.
    case setIndexHidden(MongoNamespace, name: String, hidden: Bool)
    case dropCollection(MongoNamespace)
    case dropDatabase(String)
    case renameCollection(MongoNamespace, to: MongoNamespace, dropTarget: Bool = false)

    /// The database the operation runs in.
    public var database: String {
        switch self {
        case .dropDatabase(let database): database
        default: namespace?.database ?? ""
        }
    }

    /// The collection the operation targets; nil for `dropDatabase`.
    public var namespace: MongoNamespace? {
        switch self {
        case .find(let ns, _, _, _), .aggregate(let ns, _, _), .count(let ns, _), .distinct(let ns, _, _),
            .insert(let ns, _), .update(let ns, _, _, _, _), .delete(let ns, _, _), .replace(let ns, _, _, _),
            .createIndex(let ns, _, _), .dropIndex(let ns, _), .setIndexHidden(let ns, _, _), .dropCollection(let ns),
            .renameCollection(let ns, _, _):
            ns
        case .dropDatabase: nil
        }
    }

    /// Whether the operation changes data or schema. An aggregation counts as a write when its
    /// pipeline contains `$out`/`$merge` anywhere, whatever the flag says.
    public var isWrite: Bool {
        switch self {
        case .find, .count, .distinct: false
        case .aggregate(_, let pipeline, _): !SafetyValidator.writeStages(in: pipeline, database: database).isEmpty
        default: true
        }
    }

    /// Drops and renames: the operations agents never get (D5).
    public var isDropOrRename: Bool {
        switch self {
        case .dropIndex, .dropCollection, .dropDatabase, .renameCollection: true
        default: false
        }
    }
}
