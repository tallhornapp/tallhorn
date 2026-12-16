import BSONCore
import Foundation
import SuiteCore

/// A read a cursor session opens: a find, or an aggregation with its options.
public enum CursorRequest: Hashable, Sendable {
    case find(FindQuery)
    case aggregate([BSONDocument], allowDiskUse: Bool = false, collation: BSONDocument? = nil)
}

/// Opens and reads server cursors for one caller (a Query Builder script), batch by batch, on one connection that
/// the session owns, so any number of open cursors cost one worker, not one each (QRY-10). Every operation carries
/// the session's time limit and comment; cancelling the calling task kills the server operation.
public protocol CursorSession: Sendable {
    /// Opens a cursor; returns its id.
    func open(_ request: CursorRequest, in namespace: MongoNamespace, maxTimeMS: Int32) async throws -> Int
    /// Up to `max` more documents, and no more once they reach `maxBytes` BSON bytes (the document that reaches it is
    /// kept, so every batch makes progress; nil = no budget). The rest stay for the next call. `isExhausted` once the
    /// cursor has no more.
    func next(_ cursor: Int, max: Int, maxBytes: Int?) async throws -> (documents: [BSONDocument], isExhausted: Bool)
    /// Closes one cursor (killing it on the server). Unknown ids are ignored.
    func close(_ cursor: Int) async
    /// Closes every cursor and releases the connection. The session can't be used afterwards.
    func finish() async
}

extension CursorSession {
    /// `next` without a byte budget.
    public func next(_ cursor: Int, max: Int) async throws -> (documents: [BSONDocument], isExhausted: Bool) {
        try await next(cursor, max: max, maxBytes: nil)
    }
}

extension DatabaseClient {
    /// A session that reads each cursor through `stream` into memory. Fine for in-memory and test clients; the live
    /// client overrides it with real server cursors.
    public func cursorSession() -> any CursorSession { BufferedCursorSession(client: self) }
}

/// The fallback `CursorSession`: runs the whole read on open and hands it out in batches.
public actor BufferedCursorSession: CursorSession {
    private let client: any DatabaseClient
    private var cursors: [Int: [BSONDocument]] = [:]
    private var nextID = 1

    public init(client: any DatabaseClient) {
        self.client = client
    }

    public func open(_ request: CursorRequest, in namespace: MongoNamespace, maxTimeMS: Int32) async throws -> Int {
        let target: ExplainTarget
        switch request {
        case .find(let query):
            target = .find(query)
        case .aggregate(let pipeline, let allowDiskUse, let collation):
            // `stream` can't pass a pipeline's collation, and reading without one would match other documents.
            guard collation == nil else {
                throw Problem(
                    title: String(
                        localized: "cursorSession.noPipelineCollation", defaultValue: "Collation not supported"),
                    message: String(
                        localized: "cursorSession.noPipelineCollationMessage",
                        defaultValue: "This connection can't run an aggregation with a collation."))
            }
            target = .aggregate(pipeline, allowDiskUse: allowDiskUse)
        }
        var documents: [BSONDocument] = []
        _ = try await client.stream(target, in: namespace, batchSize: 1_000, maxTimeMS: maxTimeMS) {
            documents += $0
        }
        let id = nextID
        nextID += 1
        cursors[id] = documents
        return id
    }

    public func next(_ cursor: Int, max: Int, maxBytes: Int?) async throws -> (
        documents: [BSONDocument], isExhausted: Bool
    ) {
        guard let remaining = cursors[cursor] else { throw CancellationError() }
        let batch = Array(remaining.prefix(Swift.max(1, max))).prefix(byteBudget: maxBytes)
        let rest = Array(remaining.dropFirst(batch.count))
        cursors[cursor] = rest
        return (batch, rest.isEmpty)
    }

    public func close(_ cursor: Int) async {
        cursors[cursor] = nil
    }

    public func finish() async {
        cursors = [:]
    }
}
