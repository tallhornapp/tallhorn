import Foundation

/// A named query saved from the Query Builder (QRY-05): its text, and where it belongs.
public struct SavedQuery: Identifiable, Hashable, Sendable {
    /// Where a saved query can run. A collection query reopens on its own collection; a global one runs against
    /// whatever collection the builder has chosen (a bare filter or pipeline, or text naming its own collection).
    public enum Scope: Hashable, Sendable {
        case collection(connectionID: UUID, namespace: MongoNamespace)
        case global
    }

    public let id: UUID
    public var name: String
    /// Optional folder name; nil = top level.
    public var folder: String?
    public var scope: Scope
    /// Builder text (see `QueryStatementParser`).
    public var text: String
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(), name: String, folder: String? = nil, scope: Scope, text: String, createdAt: Date = Date(),
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.folder = folder
        self.scope = scope
        self.text = text
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }

    /// Whether it's offered for `connectionID`/`namespace`: global queries always, collection queries on their own
    /// collection.
    public func applies(to connectionID: UUID?, namespace: MongoNamespace?) -> Bool {
        switch scope {
        case .global: true
        case .collection(let id, let own): id == connectionID && own == namespace
        }
    }

    /// Case- and diacritic-insensitive match on name, folder and text; every word must match.
    public func matches(_ search: String) -> Bool {
        let words = search.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return true }
        let haystack = [name, folder ?? "", text].joined(separator: "\n")
        return words.allSatisfy { haystack.localizedStandardContains($0) }
    }
}
