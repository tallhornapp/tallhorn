import BSONCore
import BisonDomain
import Foundation
import SuiteCore

/// One line in the Query Builder's console.
public struct ConsoleEntry: Hashable, Sendable, Identifiable {
    public enum Kind: String, Hashable, Sendable {
        /// `print`, `printjson`, `console.log`.
        case output
        /// Bison's notes and `console.info`/`console.debug`.
        case info
        /// Each database call a script makes (listed up to a limit per run).
        case call
        case warning
        case error
    }

    public let id: Int
    public var kind: Kind
    public var text: String

    public init(id: Int, kind: Kind, text: String) {
        self.id = id
        self.kind = kind
        self.text = text
    }
}

/// What a script works against. `confirm` gates every write through the app's `ConfirmationPolicy` (it returns
/// once the user allowed it and throws when it was refused or cancelled); `log` receives console lines as they happen.
public struct ScriptEnvironment: Sendable {
    public var client: any DatabaseClient
    /// The database `db` starts on.
    public var database: String
    /// The server-side time limit of every call the script makes (the Settings value), unless a cursor sets its own.
    public var maxTimeMS: Int32
    /// Documents per batch when a script reads a cursor.
    public var batchSize: Int
    /// BSON bytes per batch: a batch stops at the document that reaches them, however few documents that is, so a
    /// script reading large documents never holds `batchSize` of them at once.
    public var batchBytes: Int
    public var confirm: @Sendable (DatabaseOperation, _ affectedCount: Int64?) async throws -> Void
    public var log: @Sendable (ConsoleEntry.Kind, String) -> Void
    /// Called, on the thread that cancels the run and before the run returns, when it was cancelled while a write was
    /// on its way to the server: that write may still be applied. `warning` is the console line the engine logged
    /// about it.
    public var writeInterrupted: @Sendable (_ warning: String) -> Void = { _ in }

    /// 16 MiB, as mongosh, whose batches the server caps at that size.
    public static let defaultBatchBytes = 16 * 1_024 * 1_024

    public init(
        client: any DatabaseClient, database: String, maxTimeMS: Int32 = FindQuery.defaultMaxTimeMS,
        batchSize: Int = 1_000, batchBytes: Int = ScriptEnvironment.defaultBatchBytes,
        confirm: @escaping @Sendable (DatabaseOperation, Int64?) async throws -> Void,
        log: @escaping @Sendable (ConsoleEntry.Kind, String) -> Void
    ) {
        self.client = client
        self.database = database
        self.maxTimeMS = maxTimeMS
        self.batchSize = max(1, batchSize)
        self.batchBytes = max(1, batchBytes)
        self.confirm = confirm
        self.log = log
    }
}

/// What the Results tab shows after a script: a query to run and page like a single statement, a value, or nothing.
public enum ScriptResult: Hashable, Sendable {
    case none
    case query(QueryStatement, MongoNamespace)
    case value(BSONValue)
}

/// Why a script stopped. `line` and `column` point into the script (1-based) when JavaScriptCore knows them.
public struct ScriptError: Error, Hashable, Sendable {
    public var message: String
    public var line: Int?
    public var column: Int?

    public init(message: String, line: Int? = nil, column: Int? = nil) {
        self.message = message
        self.line = line
        self.column = column
    }

    /// "Line 3: ReferenceError: x is not defined".
    public var description: String {
        guard let line else { return message }
        return String(localized: "scriptEngine.errorAtLine", defaultValue: "Line \(line): \(message)")
    }

    /// The UTF-16 offset of the error in `script`, for the editor's underline.
    public func offset(in script: String) -> Int? {
        guard let line, line >= 1 else { return nil }
        var offset = 0
        var currentLine = 1
        for unit in script.utf16 {
            if currentLine == line { break }
            offset += 1
            if unit == 0x0A { currentLine += 1 }
        }
        guard currentLine == line else { return nil }
        return offset + max(0, (column ?? 1) - 1)
    }
}
