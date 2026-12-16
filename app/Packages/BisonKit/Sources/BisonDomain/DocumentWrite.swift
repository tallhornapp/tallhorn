import BSONCore
import Foundation

/// How a saved document edit reaches the server (EDT-03, EDT-04), from `DocumentUpdate.write(replacingWith:)`. The
/// document editor and inline cell edits both save through it, so they address fields the same way.
public enum DocumentWrite: Sendable, Hashable {
    /// An update document: `$set`/`$unset` of the changed paths.
    case update(BSONDocument)
    /// An update pipeline: whole top-level fields written by exact name (`$mergeObjects`, `$unset`/`$unsetField`), or a
    /// replacement whose top-level names start with `$` (`$replaceWith: { $literal: … }`).
    case pipeline([BSONDocument])
    /// A replacement document (`replaceOne`).
    case replace(BSONDocument)

    /// The operation the write gate checks (`ConfirmationPolicy`) and shows in a confirmation.
    public func operation(in namespace: MongoNamespace, filter: BSONDocument) -> DatabaseOperation {
        switch self {
        case .update(let update): .update(namespace, filter: filter, update: .document(update), multi: false)
        case .pipeline(let stages): .update(namespace, filter: filter, update: .pipeline(stages), multi: false)
        case .replace(let replacement): .replace(namespace, filter: filter, replacement: replacement)
        }
    }

    /// Sends the write to one document matching `filter`.
    public func perform(
        on client: any DatabaseClient, filter: BSONDocument, in namespace: MongoNamespace, maxTimeMS: Int32
    ) async throws -> WriteResult {
        switch self {
        case .update(let update):
            try await client.update(filter, with: update, in: namespace, multi: false, maxTimeMS: maxTimeMS)
        case .pipeline(let stages):
            try await client.update(filter, pipeline: stages, in: namespace, maxTimeMS: maxTimeMS)
        case .replace(let replacement):
            try await client.replace(filter, with: replacement, in: namespace, maxTimeMS: maxTimeMS)
        }
    }
}
