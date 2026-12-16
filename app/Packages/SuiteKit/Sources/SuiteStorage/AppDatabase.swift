import Foundation
import GRDB

/// An app's local SQLite database (GRDB): WAL mode on disk, or in memory for tests and previews.
///
/// Schema changes are ordered, named migrations. A migration that has shipped is never edited;
/// add a new one instead (GRDB records applied migrations in `grdb_migrations`).
public final class AppDatabase: Sendable {
    public struct Migration: Sendable {
        public let id: String
        public let migrate: @Sendable (Database) throws -> Void

        public init(_ id: String, migrate: @escaping @Sendable (Database) throws -> Void) {
            self.id = id
            self.migrate = migrate
        }
    }

    public let writer: any DatabaseWriter

    /// Opens (creating directories as needed) and migrates the database at `url`.
    public convenience init(url: URL, migrations: [Migration]) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try self.init(writer: DatabasePool(path: url.path, configuration: Self.configuration), migrations: migrations)
    }

    /// An in-memory database with the same schema — for tests and demo mode.
    public static func inMemory(migrations: [Migration]) throws -> AppDatabase {
        try AppDatabase(writer: DatabaseQueue(configuration: configuration), migrations: migrations)
    }

    init(writer: any DatabaseWriter, migrations: [Migration]) throws {
        self.writer = writer
        var migrator = DatabaseMigrator()
        for migration in migrations {
            migrator.registerMigration(migration.id, migrate: migration.migrate)
        }
        try migrator.migrate(writer)
    }

    /// Identifiers of applied migrations, oldest first.
    public func appliedMigrations() throws -> [String] {
        try writer.read { db in try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations") }
    }

    public func read<T: Sendable>(_ body: @Sendable (Database) throws -> T) throws -> T {
        try writer.read(body)
    }

    public func write<T: Sendable>(_ body: @Sendable (Database) throws -> T) throws -> T {
        try writer.write(body)
    }

    /// Reads without blocking the caller: the work runs on the database's own queue while the caller suspends.
    /// (Separately named so existing synchronous `read` calls in async contexts keep resolving to the sync one.)
    public func asyncRead<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await writer.read(body)
    }

    /// Writes (in a transaction) without blocking the caller.
    public func asyncWrite<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await writer.write(body)
    }

    private static var configuration: Configuration {
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        configuration.label = "AppDatabase"
        return configuration
    }
}
