import BSONCore
import CMongo
import Foundation
import SuiteCore

/// A libmongoc failure (error API v2: server errors carry `domain == .server` and the server's code).
public struct MongoError: Error, Sendable, Hashable, CustomStringConvertible {
    public enum Domain: Sendable, Hashable {
        case server
        case writeConcern
        case client  // everything the driver reports itself: topology, stream, protocol, …
    }

    public var domain: Domain
    public var rawDomain: UInt32
    public var code: UInt32
    public var message: String
    /// The server's `codeName` (e.g. "Unauthorized"), when a reply was available.
    public var codeName: String?
    public var labels: [String]
    public var reply: BSONDocument?

    public init(
        domain: Domain, rawDomain: UInt32 = 0, code: UInt32, message: String, codeName: String? = nil,
        labels: [String] = [], reply: BSONDocument? = nil
    ) {
        self.domain = domain
        self.rawDomain = rawDomain
        self.code = code
        self.message = message
        self.codeName = codeName
        self.labels = labels
        self.reply = reply
    }

    init(_ error: bson_error_t, reply: BSONDocument? = nil) {
        let message = withUnsafeBytes(of: error.message) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        let domain: Domain =
            switch error.domain {
            case MONGOC_ERROR_SERVER.rawValue: .server
            case MONGOC_ERROR_WRITE_CONCERN.rawValue: .writeConcern
            default: .client
            }
        let (codeName, labels) = Self.serverDetails(in: reply)
        self.init(
            domain: domain, rawDomain: error.domain, code: error.code, message: message, codeName: codeName,
            labels: labels, reply: reply)
    }

    /// `codeName` and `errorLabels` from a server reply.
    static func serverDetails(in reply: BSONDocument?) -> (codeName: String?, labels: [String]) {
        guard let reply else { return (nil, []) }
        var codeName: String?
        if case .string(let name) = reply["codeName"] { codeName = name }
        guard case .array(let values) = reply["errorLabels"] else { return (codeName, []) }
        return (codeName, values.values.compactMap { if case .string(let label) = $0 { label } else { nil } })
    }

    /// libmongoc's generic "stream" / "server selection" codes (client domain).
    var isServerSelection: Bool { rawDomain == MONGOC_ERROR_SERVER_SELECTION.rawValue }
    var isStream: Bool { rawDomain == MONGOC_ERROR_STREAM.rawValue }
    /// Wrong credentials, mechanism or auth database (server- or driver-reported).
    public var isAuthenticationFailure: Bool {
        (domain == .server && code == ServerCode.authenticationFailed)
            || (rawDomain == MONGOC_ERROR_CLIENT.rawValue && code == MONGOC_ERROR_CLIENT_AUTHENTICATE.rawValue)
    }

    public var description: String {
        let name = codeName.map { " \($0)" } ?? ""
        return "\(message) (\(domain == .server ? "server" : "driver") code \(code)\(name))"
    }

    /// Server codes we explain specifically.
    enum ServerCode {
        static let unauthorized: UInt32 = 13
        static let authenticationFailed: UInt32 = 18
        static let maxTimeMSExpired: UInt32 = 50
        static let namespaceNotFound: UInt32 = 26
        static let commandNotFound: UInt32 = 59
        static let documentValidationFailure: UInt32 = 121
        static let commandNotSupportedOnView: UInt32 = 166
        static let exceededTimeLimit: UInt32 = 262
        static let duplicateKey: UInt32 = 11000
        /// The server stopped the operation part way: a kill (Interrupted), a step-down, a shutdown, or a cursor or
        /// plan killed under it.
        static let interruptions: Set<UInt32> = [11601, 11602, 11600, 91, 189, 237, 175]
    }

    /// How an operation that reached the server ended without saying what it did.
    public enum Interruption: Sendable, Hashable {
        /// The server stopped it: a kill (a cancel), a step-down or a shutdown.
        case interrupted
        /// It reached its time limit (`maxTimeMS`).
        case timeLimit
        /// The connection failed while it waited for the reply (a socket error or timeout).
        case connectionLost
    }

    /// Set when the operation had reached the server and stopped before it finished: a write that fails this way may
    /// have been partly applied. Nil for every other failure: refused before anything ran (server selection, a
    /// connect, a bad command), or a reply that says what happened (write errors, write-concern errors).
    public var interruption: Interruption? {
        switch domain {
        case .server:
            if [ServerCode.maxTimeMSExpired, ServerCode.exceededTimeLimit].contains(code) { return .timeLimit }
            return ServerCode.interruptions.contains(code) ? .interrupted : nil
        case .client:
            // A connection that couldn't be made (name lookup, connect) never carried the operation.
            let beforeSending = [
                MONGOC_ERROR_STREAM_NAME_RESOLUTION.rawValue, MONGOC_ERROR_STREAM_CONNECT.rawValue,
                MONGOC_ERROR_STREAM_NOT_ESTABLISHED.rawValue,
            ]
            return isStream && !beforeSending.contains(code) ? .connectionLost : nil
        case .writeConcern:
            return nil
        }
    }

    /// Which name `invalidName` refuses.
    enum NameKind {
        case database
        case collection
    }

    /// A name libmongoc would cut short: it takes names as C strings, which end at the first NUL, so a command for
    /// "prod\0_sandbox" would reach "prod".
    static func invalidName(_ kind: NameKind) -> MongoError {
        MongoError(
            domain: .client, rawDomain: MONGOC_ERROR_NAMESPACE.rawValue, code: MONGOC_ERROR_NAMESPACE_INVALID.rawValue,
            message: kind == .database
                ? String(
                    localized: "mongoError.databaseNameHasNUL",
                    defaultValue: "Database names can't contain a NUL character.")
                : String(
                    localized: "mongoError.collectionNameHasNUL",
                    defaultValue: "Collection names can't contain a NUL character."))
    }

    /// Refuses a database or collection name that contains a NUL, before it becomes a C string.
    static func checkName(_ name: String, _ kind: NameKind) throws(MongoError) {
        if name.utf8.contains(0) { throw invalidName(kind) }
    }

    /// Every worker of its own (`MongoPool.makeWorker`) is reading: another export or script has to wait.
    static func workersExhausted(limit: Int) -> MongoError {
        MongoError(
            domain: .client, code: 0,
            message: String(
                localized: "mongoError.readersBusy",
                defaultValue:
                    "\(limit) exports or scripts are already reading from this connection. Wait for one to finish, then try again."
            ))
    }

    /// Every client in the pool is in use. `makeWorker`'s cap keeps this from happening; it's an error, not a wait.
    static var poolExhausted: MongoError {
        MongoError(
            domain: .client, code: 0,
            message: String(
                localized: "mongoError.poolExhausted",
                defaultValue: "Every connection Tallhorn keeps for this server is in use. Try again in a moment."))
    }

    /// E11000 from a write ("another document has it") or an index build ("the collection has duplicates").
    private func duplicateKeyProblem(details: String) -> Problem {
        let duplicate = Self.duplicateKey(in: reply, message: message)
        if message.contains("Index build failed") || message.contains("index build") {
            return Problem(
                title: duplicate.map {
                    String(
                        localized: "mongoError.hasDuplicateValues", defaultValue: "“\($0.field)” has duplicate values")
                } ?? String(localized: "mongoError.theIndexCantBe", defaultValue: "The index can't be unique"),
                message: duplicate.map {
                    String(
                        localized: "mongoError.moreThanOneDocument",
                        defaultValue:
                            "More than one document has \($0.value), and a unique index needs every value once.")
                }
                    ?? String(
                        localized: "mongoError.someDocumentsShareA",
                        defaultValue: "Some documents share a value, and a unique index needs every value once."),
                recoverySuggestion: String(
                    localized: "mongoError.changeOrRemoveThe",
                    defaultValue: "Change or remove the duplicates, or create the index without Unique."),
                details: details)
        }
        return Problem(
            title: String(
                localized: "mongoError.aDocumentWithThis", defaultValue: "A document with this value already exists"),
            message: duplicate.map { duplicate in
                duplicate.index.isEmpty
                    ? String(
                        localized: "mongoError.anotherDocumentHas",
                        defaultValue: "Another document already has \(duplicate.value).")
                    : String(
                        localized: "mongoError.anotherDocumentAlreadyHas",
                        defaultValue:
                            "Another document already has \(duplicate.value), and “\(duplicate.index)” allows each value once."
                    )
            } ?? message,
            recoverySuggestion: String(
                localized: "mongoError.useADifferentValue",
                defaultValue: "Use a different value, or edit the other document."),
            details: details)
    }

    /// The duplicated value and its index, from a write error's `keyValue`/`keyPattern` or from the message
    /// (`… index: status_1 dup key: { status: "new" }`, which index builds report).
    static func duplicateKey(in reply: BSONDocument?, message: String) -> (field: String, value: String, index: String)?
    {
        let index =
            message.range(of: "index: ").map { range in
                String(message[range.upperBound...].prefix { $0 != " " })
            } ?? ""
        if case .document(let keyValue)? = reply?["keyValue"], let first = keyValue.first(where: { _ in true }) {
            let value = keyValue.map { "\($0.key): \(ShellSyntax.render($0.value, style: .compact))" }
                .joined(separator: ", ")
            return (first.key, DisplayFormatter.truncate(DisplayFormatter.sanitized(value), to: 120), index)
        }
        guard let range = message.range(of: "dup key: ") else { return nil }
        let value = String(message[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "{} "))
        let field = String(value.prefix { $0 != ":" })
        guard !field.isEmpty else { return nil }
        return (field, DisplayFormatter.truncate(DisplayFormatter.sanitized(value), to: 120), index)
    }

    /// The failing rules of a schema validation error (`errInfo.details`, MongoDB 5.0+): "“name”: type did not match
    /// (string expected)". Nil when the server didn't say (older servers, other validators).
    static func validationSummary(_ reply: BSONDocument?) -> String? {
        guard case .document(let info)? = reply?["errInfo"], case .document(let details)? = info["details"] else {
            return nil
        }
        var lines: [String] = []
        func visit(_ value: BSONValue, property: String?) {
            switch value {
            case .array(let items):
                for item in items.values { visit(item, property: property) }
            case .document(let rule):
                var name = property
                if case .string(let propertyName)? = rule["propertyName"] { name = propertyName }
                if case .string(let reason)? = rule["reason"], lines.count < 3 {
                    var line = name.map { "“\(DisplayFormatter.key($0))”: \(reason)" } ?? reason
                    if case .document(let specified)? = rule["specifiedAs"] {
                        line += " (\(ShellSyntax.render(.document(specified), style: .compact)))"
                    }
                    lines.append(DisplayFormatter.truncate(DisplayFormatter.sanitized(line), to: 160))
                }
                // `required` and `additionalProperties` name the fields and give no `reason` (QA 2026-11-16 B6: a
                // document without a required field got no rule at all).
                func names(_ key: String) -> String? {
                    guard case .array(let fields)? = rule[key], lines.count < 3 else { return nil }
                    let list = fields.values.compactMap { field -> String? in
                        if case .string(let field) = field { "“\(DisplayFormatter.key(field))”" } else { nil }
                    }
                    return list.isEmpty ? nil : list.prefix(5).formatted(.list(type: .and))
                }
                if let missing = names("missingProperties") {
                    let line = String(
                        localized: "mongoError.missingRequiredFields", defaultValue: "Missing required: \(missing)")
                    lines.append(DisplayFormatter.truncate(DisplayFormatter.sanitized(line), to: 160))
                }
                if let extra = names("additionalProperties") {
                    let line = String(
                        localized: "mongoError.fieldsNotAllowed", defaultValue: "Not allowed here: \(extra)")
                    lines.append(DisplayFormatter.truncate(DisplayFormatter.sanitized(line), to: 160))
                }
                for element in rule where element.key != "specifiedAs" && element.key != "consideredValue" {
                    visit(element.value, property: name)
                }
            default:
                break
            }
        }
        visit(.document(details), property: nil)
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// A user-facing explanation. `host` names the deployment in titles, e.g. "localhost:27017".
    public func problem(host: String) -> Problem {
        let details = description
        if domain == .writeConcern {
            return Problem(
                title: String(
                    localized: "mongoError.theWriteWasntConfirmed", defaultValue: "The write wasn't confirmed"),
                message: message,
                recoverySuggestion: String(
                    localized: "mongoError.theChangeMayStill",
                    defaultValue:
                        "The change may still have been made. Check the write concern (w, wtimeoutMS) in the connection string."
                ),
                details: details)
        }
        if isAuthenticationFailure {
            return Problem(
                title: String(localized: "mongoError.signInToFailed", defaultValue: "Sign-in to \(host) failed"),
                message: String(
                    localized: "mongoError.theServerRejectedThe",
                    defaultValue: "The server rejected the user name or password."),
                recoverySuggestion: String(
                    localized: "mongoError.checkTheCredentialsAnd",
                    defaultValue: "Check the credentials and the authentication database (authSource)."),
                details: details)
        }
        if domain == .server {
            switch code {
            case ServerCode.unauthorized:
                return Problem(
                    title: String(localized: "mongoError.notAllowed", defaultValue: "Not allowed"),
                    message: String(
                        localized: "mongoError.thisUserDoesntHave",
                        defaultValue: "This user doesn't have permission for that operation."),
                    recoverySuggestion: String(
                        localized: "mongoError.askAnAdministratorFor",
                        defaultValue: "Ask an administrator for the required role."),
                    details: details)
            case ServerCode.maxTimeMSExpired:
                return Problem(
                    title: String(localized: "mongoError.theQueryTookToo", defaultValue: "The query took too long"),
                    message: String(
                        localized: "mongoError.theServerStoppedIt",
                        defaultValue: "The server stopped it when it reached the time limit."),
                    recoverySuggestion: String(
                        localized: "mongoError.narrowTheFilterOr", defaultValue: "Narrow the filter or add an index."),
                    details: details)
            case ServerCode.documentValidationFailure:
                return Problem(
                    title: String(
                        localized: "mongoError.theDocumentDoesntPass",
                        defaultValue: "The document doesn't pass the collection's validation"),
                    message: Self.validationSummary(reply) ?? message,
                    recoverySuggestion: String(
                        localized: "mongoError.changeTheDocumentTo",
                        defaultValue: "Change the document to match the validation rules, then try again."),
                    details: details)
            case ServerCode.duplicateKey:
                return duplicateKeyProblem(details: details)
            case ServerCode.commandNotSupportedOnView:
                return Problem(
                    title: String(localized: "mongoError.thisIsAView", defaultValue: "This is a view"),
                    message: String(
                        localized: "mongoError.aViewShowsThe",
                        defaultValue: "A view shows the results of a pipeline, so its documents can't be changed."),
                    recoverySuggestion: String(
                        localized: "mongoError.changeTheCollectionIt",
                        defaultValue: "Change the collection it reads from instead."),
                    details: details)
            default:
                return Problem(
                    title: String(
                        localized: "mongoError.theServerReturnedAn", defaultValue: "The server returned an error"),
                    message: message, details: details)
            }
        }
        if isServerSelection || isStream {
            return Problem(
                title: String(localized: "mongoError.cantReach", defaultValue: "Can't reach \(host)"),
                message: String(
                    localized: "mongoError.noServerRespondedIn", defaultValue: "No server responded in time."),
                recoverySuggestion: String(
                    localized: "mongoError.checkTheHostName",
                    defaultValue: "Check the host name, that the server is running and that your network allows it."),
                details: details)
        }
        if rawDomain == MONGOC_ERROR_NAMESPACE.rawValue {
            return Problem(
                title: String(localized: "mongoError.theNameIsntValid", defaultValue: "The name isn't valid"),
                message: message, details: details)
        }
        return Problem(
            title: String(
                localized: "mongoError.theMongodbDriverReported", defaultValue: "The MongoDB driver reported an error"),
            message: message, details: details)
    }
}
