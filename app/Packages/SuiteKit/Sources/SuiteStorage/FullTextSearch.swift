import Foundation
import GRDB

/// SQLite FTS5 helpers: building safe `MATCH` patterns from free text, and keeping an index in sync with a table.
///
/// Both assume the default-style `unicode61` tokenizer, which splits text on anything that is not a letter or a
/// number. Punctuation-heavy text (`{"age": {"$gt": 21}}`) therefore indexes as its words (`age`, `gt`, `21`).
public enum FullTextSearch {
    /// The tokenizer `createExternalContentIndex` uses unless told otherwise: case- and diacritic-insensitive.
    public static let defaultTokenizer = "unicode61 remove_diacritics 2"

    /// Turns what a person typed into an FTS5 `MATCH` pattern, or `nil` when there is nothing to search for.
    ///
    /// Every whitespace-separated word becomes a quoted phrase with prefix matching (`"word"*`), and the phrases
    /// are ANDed. Quoting means FTS5 syntax in the input (`"`, `*`, `^`, `:`, `(`, `AND`, `OR`, `NOT`, `NEAR`) is
    /// matched as text and can never change or break the query. Words with no letters or digits are dropped,
    /// because the tokenizer would produce an empty phrase for them.
    public static func pattern(for userQuery: String) -> String? {
        let phrases =
            userQuery
            .split(whereSeparator: \.isWhitespace)
            .filter { word in word.contains { $0.isLetter || $0.isNumber } }
            .map { word in "\"" + word.replacingOccurrences(of: "\"", with: "\"\"") + "\"*" }
        return phrases.isEmpty ? nil : phrases.joined(separator: " ")
    }

    /// Creates an external-content FTS5 table `index` over `columns` of `table`, plus the triggers that keep it in
    /// sync on insert, delete and updates of those columns, and indexes the rows already in `table`.
    ///
    /// `rowID` must be an `INTEGER PRIMARY KEY` column: an implicit rowid can be renumbered by `VACUUM`, which
    /// would silently detach the index from its rows. Indexed columns should be `NOT NULL` text.
    public static func createExternalContentIndex(
        _ index: String, on table: String, rowID: String, columns: [String],
        tokenizer: String = defaultTokenizer, in db: Database
    ) throws {
        let fts = index.quotedDatabaseIdentifier
        let source = table.quotedDatabaseIdentifier
        let key = rowID.quotedDatabaseIdentifier
        let names = columns.map(\.quotedDatabaseIdentifier)
        let columnList = names.joined(separator: ", ")
        func values(_ row: String) -> String { ([key] + names).map { "\(row).\($0)" }.joined(separator: ", ") }
        func literal(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "''") + "'" }

        try db.execute(
            sql: """
                CREATE VIRTUAL TABLE \(fts) USING fts5(\(columnList), content=\(literal(table)), \
                content_rowid=\(literal(rowID)), tokenize=\(literal(tokenizer)));
                CREATE TRIGGER \((index + "_ai").quotedDatabaseIdentifier) AFTER INSERT ON \(source) BEGIN
                    INSERT INTO \(fts)(rowid, \(columnList)) VALUES (\(values("new")));
                END;
                CREATE TRIGGER \((index + "_ad").quotedDatabaseIdentifier) AFTER DELETE ON \(source) BEGIN
                    INSERT INTO \(fts)(\(fts), rowid, \(columnList)) VALUES ('delete', \(values("old")));
                END;
                CREATE TRIGGER \((index + "_au").quotedDatabaseIdentifier) AFTER UPDATE OF \(columnList) ON \(source)
                BEGIN
                    INSERT INTO \(fts)(\(fts), rowid, \(columnList)) VALUES ('delete', \(values("old")));
                    INSERT INTO \(fts)(rowid, \(columnList)) VALUES (\(values("new")));
                END;
                INSERT INTO \(fts)(\(fts)) VALUES ('rebuild');
                """)
    }
}
