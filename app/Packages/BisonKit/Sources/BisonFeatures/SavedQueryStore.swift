import BisonDomain
import Foundation
import OSLog
import Synchronization

/// Saved queries in one local JSON file (`SavedQueries.json` in the data directory). Local only: it isn't synced
/// or shared, and it's small enough to rewrite whole, atomically, on every change.
///
/// Only a missing file counts as "no queries yet". A file Bison can't read is an error (and isn't cached, so a later
/// read can succeed); one it can read but not decode is moved aside, and nothing is written until that move
/// succeeded; a file from a newer Bison is left alone and refuses writes, whatever its entries look like. So a
/// downgrade, a permissions problem or a damaged file never loses queries.
///
/// The file is read and written off the main actor (`@concurrent`): the methods are called from the main actor's
/// models, and would otherwise run there.
nonisolated public final class FileSavedQueries: SavedQueryStore {
    public enum StoreError: Error, Equatable {
        /// The file was written by a newer Bison (format `version`).
        case newerFormat(Int)
    }

    /// The file operations the store needs, so tests can make them fail.
    package struct Files: Sendable {
        package var read: @Sendable (URL) throws -> Data
        package var write: @Sendable (Data, URL) throws -> Void
        package var move: @Sendable (URL, URL) throws -> Void

        package init(
            read: @escaping @Sendable (URL) throws -> Data, write: @escaping @Sendable (Data, URL) throws -> Void,
            move: @escaping @Sendable (URL, URL) throws -> Void
        ) {
            self.read = read
            self.write = write
            self.move = move
        }

        package static let live = Files(
            read: { try Data(contentsOf: $0) },
            write: { data, url in
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            },
            move: { try FileManager.default.moveItem(at: $0, to: $1) })
    }

    static let format = "tallhorn.savedQueries"
    static let version = 1
    private static let logger = Logger(subsystem: "app.tallhorn.features", category: "saved-queries")

    private let url: URL
    private let files: Files
    /// nil until first read. The lock also serializes writes.
    private let cache = Mutex<[SavedQuery]?>(nil)

    public convenience init(url: URL) { self.init(url: url, files: .live) }

    package init(url: URL, files: Files) {
        self.url = url
        self.files = files
    }

    @concurrent
    public func all() async throws -> [SavedQuery] {
        try cache.withLock { cache in try loaded(&cache) }.sortedForDisplay()
    }

    @concurrent
    public func save(_ query: SavedQuery) async throws {
        try update { queries in
            if let index = queries.firstIndex(where: { $0.id == query.id }) {
                queries[index] = query
            } else {
                queries.append(query)
            }
        }
    }

    @concurrent
    public func delete(_ id: UUID) async throws {
        try update { queries in queries.removeAll { $0.id == id } }
    }

    @concurrent
    public func deleteQueries(ofConnection connectionID: UUID) async throws {
        try update { queries in
            queries.removeAll { query in
                if case .collection(let owner, _) = query.scope { return owner == connectionID }
                return false
            }
        }
    }

    // MARK: File

    private func update(_ change: (inout [SavedQuery]) -> Void) throws {
        try cache.withLock { cache in
            var queries = try loaded(&cache)
            change(&queries)
            try write(queries)
            cache = queries
        }
    }

    private func loaded(_ cache: inout [SavedQuery]?) throws -> [SavedQuery] {
        if let cache { return cache }
        let queries = try read()
        cache = queries
        return queries
    }

    private func read() throws -> [SavedQuery] {
        let data: Data
        do {
            data = try files.read(url)
        } catch let error where Self.isMissingFile(error) {
            return []
        }
        // The version first: a newer Bison may have changed the entries too, and its file must stay as it is.
        if let header = try? Self.decoder.decode(Header.self, from: data), header.version > Self.version {
            throw StoreError.newerFormat(header.version)
        }
        do {
            let file = try Self.decoder.decode(File.self, from: data)
            guard file.format == Self.format else {
                throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "another format"))
            }
            return file.queries.compactMap(\.query)
        } catch {
            try moveAside(because: error)
            return []
        }
    }

    static func isMissingFile(_ error: any Error) -> Bool {
        switch error {
        case let error as CocoaError: error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile
        case let error as POSIXError: error.code == .ENOENT
        default: false
        }
    }

    private func write(_ queries: [SavedQuery]) throws {
        let file = File(
            format: Self.format, version: Self.version, queries: queries.sortedForDisplay().map(Entry.init))
        try files.write(try Self.encoder.encode(file), url)
    }

    /// Keeps an unreadable file for the user instead of replacing it with an empty list. When it can't be moved,
    /// this throws, so nothing is written over it.
    private func moveAside(because error: any Error) throws {
        let aside = url.deletingPathExtension().appendingPathExtension("unreadable-\(UUID().uuidString).json")
        try files.move(url, aside)
        Self.logger.error(
            "Saved queries unreadable; moved aside: \(String(describing: error), privacy: .private)")
    }

    // MARK: Format

    /// Pretty-printed with sorted keys so the file diffs cleanly if a user inspects or backs it up.
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(FileSavedQueries.dateStyle))
        }
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            return try FileSavedQueries.dateStyle.parse(try container.decode(String.self))
        }
        return decoder
    }()

    private static let dateStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    private struct File: Codable {
        var format: String
        var version: Int
        var queries: [Entry]
    }

    /// Just the version, which decodes whatever the entries look like.
    private struct Header: Decodable {
        var version: Int
    }

    /// One query. `connection`/`database`/`collection` are absent for global queries.
    private struct Entry: Codable {
        var id: UUID
        var name: String
        var folder: String?
        var connection: UUID?
        var database: String?
        var collection: String?
        var text: String
        var createdAt: Date
        var updatedAt: Date

        init(_ query: SavedQuery) {
            id = query.id
            name = query.name
            folder = query.folder
            if case .collection(let owner, let namespace) = query.scope {
                connection = owner
                database = namespace.database
                collection = namespace.collection
            }
            text = query.text
            createdAt = query.createdAt
            updatedAt = query.updatedAt
        }

        var query: SavedQuery? {
            let scope: SavedQuery.Scope
            switch (connection, database, collection) {
            case (nil, nil, nil):
                scope = .global
            case (let owner?, let database?, let collection?):
                scope = .collection(
                    connectionID: owner, namespace: MongoNamespace(database: database, collection: collection))
            default:
                return nil  // half a scope: skip it rather than guess where it runs
            }
            return SavedQuery(
                id: id, name: name, folder: folder, scope: scope, text: text, createdAt: createdAt,
                updatedAt: updatedAt)
        }
    }
}
