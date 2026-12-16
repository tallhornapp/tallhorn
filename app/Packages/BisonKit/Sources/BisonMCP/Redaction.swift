import BSONCore
import BisonDomain
import Foundation
import MCPCore
import MCPPolicy
import MCPWire

/// Field-name redaction over BSON (MCP-03, MCP-34). Runs on query results after the query, so a
/// projection can't avoid it, and keeps key order (JSON dictionaries downstream would not).
extension Redactor {
    /// `document` with the value of every matching field, at any depth, replaced by `"[redacted]"`.
    func redact(_ document: BSONDocument) -> BSONDocument {
        guard !isEmpty else { return document }
        let elements = document.map { element -> (String, BSONValue) in
            if redacts(field: element.key) { return (element.key, .string(Self.placeholder)) }
            return (element.key, redact(element.value))
        }
        return (try? BSONDocument(elements)) ?? document
    }

    func redact(_ value: BSONValue) -> BSONValue {
        switch value {
        case .document(let document): .document(redact(document))
        case .array(let array): .array(BSONDocument(array: array.values.map(redact)))
        default: value
        }
    }
}

/// Refuses queries that would read redacted values through another name or an oracle: filtering,
/// sorting or grouping on a redacted field, `$`-path references to one (`{x: "$password"}`),
/// `$getField` with a computed name, `$objectToArray` (which turns field names into values), `system.*` collections
/// (which hold credentials) and MongoDB's own `local` and `config` databases (MCP-36).
enum RedactionGuard {
    /// A problem, or nil when the operation is fine.
    static func check(_ operation: DatabaseOperation, redactor: Redactor) -> String? {
        if isInternalDatabase(operation.database) { return internalDatabaseMessage }
        if let namespace = operation.namespace, isSystemCollection(namespace.collection) {
            return systemCollectionMessage
        }
        switch operation {
        case .find(_, let filter, let projection, let sort):
            return checkQuery(filter, redactor: redactor, what: "filter")
                ?? projection.flatMap { checkProjection($0, redactor: redactor) }
                ?? sort.flatMap { checkQuery($0, redactor: redactor, what: "sort") }
        case .count(_, let filter):
            return checkQuery(filter, redactor: redactor, what: "filter")
        case .distinct(_, let field, let filter):
            if redactor.redacts(path: field) { return redactedMessage(field, what: "field") }
            return checkQuery(filter, redactor: redactor, what: "filter")
        case .aggregate(let namespace, let pipeline, _):
            for reference in SafetyValidator.referencedNamespaces(pipeline, database: namespace.database) {
                guard let target = reference.namespace else { continue }
                if isInternalDatabase(target.database) { return internalDatabaseMessage }
                if isSystemCollection(target.collection) { return systemCollectionMessage }
            }
            if let stage = diagnosticStage(in: .array(BSONDocument(array: pipeline.map { .document($0) }))) {
                return "The pipeline uses \(stage), which reports server internals such as host names; "
                    + "agents can't use it."
            }
            return checkQuery(
                BSONDocument(array: pipeline.map { .document($0) }), redactor: redactor, what: "pipeline")
        case .update(_, let filter, let update, _, _):
            let updateValue: BSONValue =
                switch update {
                case .document(let document): .document(document)
                case .pipeline(let stages): .array(BSONDocument(array: stages.map { .document($0) }))
                }
            // A classic update's values are literals (the server never evaluates `$paths` there); only update
            // pipelines hold expressions.
            // A classic update's values are literals; `$paths` there are refused anyway, since an agent writing one
            // likely expects a copy. Only update pipelines hold expressions with literal keys to check.
            let expressions: String? =
                if case .pipeline = update {
                    checkValues(updateValue, redactor: redactor, what: "update")
                } else {
                    checkLiteralPaths(updateValue, redactor: redactor)
                }
            return checkQuery(filter, redactor: redactor, what: "filter")
                ?? checkUpdateTargets(updateValue, redactor: redactor)
                ?? expressions
        case .delete(_, let filter, _), .replace(_, let filter, _, _):
            return checkQuery(filter, redactor: redactor, what: "filter")
        default:
            return nil
        }
    }

    private static func checkLiteralPaths(_ value: BSONValue, redactor: Redactor) -> String? {
        guard !redactor.isEmpty else { return nil }
        switch value {
        case .string(let path) where path.hasPrefix("$") && !path.hasPrefix("$$"):
            let field = String(path.dropFirst())
            return redactor.redacts(path: field) ? redactedMessage(field, what: "update") : nil
        case .document(let document), .array(let document):
            for element in document {
                if let problem = checkLiteralPaths(element.value, redactor: redactor) { return problem }
            }
            return nil
        default:
            return nil
        }
    }

    /// A find projection: top-level keys are output names or inclusion paths (redaction runs on the output), but a
    /// `$elemMatch` projection reveals whether an element matched, so its field and its condition are checked like a
    /// filter. Everything else is an expression.
    private static func checkProjection(_ projection: BSONDocument, redactor: Redactor) -> String? {
        guard !redactor.isEmpty else { return nil }
        for element in projection {
            if case .document(let spec) = element.value, let condition = spec["$elemMatch"] {
                if redactor.redacts(path: element.key) { return redactedMessage(element.key, what: "projection") }
                if case .document(let query) = condition,
                    let problem = checkQuery(query, redactor: redactor, what: "projection")
                {
                    return problem
                }
            }
            if let problem = checkValues(element.value, redactor: redactor, what: "projection") { return problem }
        }
        return nil
    }

    /// `$rename: {password: "p"}` would move a redacted value to a visible name. Writing to a redacted field
    /// (`$set`, `$unset`) reveals nothing, so only rename sources are refused.
    private static func checkUpdateTargets(_ update: BSONValue, redactor: Redactor) -> String? {
        guard !redactor.isEmpty, case .document(let document) = update,
            case .document(let renames)? = document["$rename"]
        else { return nil }
        for rename in renames where redactor.redacts(path: rename.key) {
            return redactedMessage(rename.key, what: "update")
        }
        return nil
    }

    /// Stages whose output describes the deployment (`host`, `localTime`, other sessions), not documents (MCP-36).
    static let diagnosticStages: Set<String> = [
        "$collStats", "$indexStats", "$planCacheStats", "$currentOp", "$listSessions", "$listLocalSessions",
        "$listSampledQueries", "$shardedDataDistribution", "$querySettings", "$listClusterCatalog",
    ]

    /// The first diagnostic stage anywhere in a pipeline, including inside `$facet`, `$lookup` and `$unionWith`.
    static func diagnosticStage(in value: BSONValue) -> String? {
        switch value {
        case .document(let document), .array(let document):
            for element in document {
                if diagnosticStages.contains(element.key) { return element.key }
                if let nested = diagnosticStage(in: element.value) { return nested }
            }
            return nil
        default:
            return nil
        }
    }

    static func isSystemCollection(_ name: String) -> Bool { name.hasPrefix("system.") }

    static let systemCollectionMessage =
        "Agents can't read system collections (system.*); they hold credentials and server internals."

    /// MongoDB's own databases. `local` holds the oplog, which copies every write (`admin.system.users` included), and
    /// the startup log with the server's host name and paths; `config` lists shards and mongos hosts. Database names
    /// differ only in case on one server (it refuses the second), so the comparison ignores case.
    static func isInternalDatabase(_ name: String) -> Bool { internalDatabases.contains(name.lowercased()) }

    static let internalDatabases: Set<String> = ["local", "config"]

    static let internalDatabaseMessage =
        "Agents can't use MongoDB's own local and config databases; they hold copies of every write and the "
        + "deployment's host names."

    /// Keys (field names and dotted paths) and `$`-path values.
    private static func checkQuery(_ document: BSONDocument, redactor: Redactor, what: String) -> String? {
        guard !redactor.isEmpty else { return nil }
        for element in document {
            if !element.key.hasPrefix("$"), redactor.redacts(path: element.key) {
                return redactedMessage(element.key, what: what)
            }
            if let problem = checkOperator(element.key, value: element.value, redactor: redactor, what: what) {
                return problem
            }
            switch element.value {
            case .document(let child), .array(let child):
                if let problem = checkQuery(child, redactor: redactor, what: what) { return problem }
            case .string(let path) where fieldNameKeys.contains(element.key):
                if redactor.redacts(path: path) { return redactedMessage(path, what: what) }
            case .string(let path):
                if let problem = checkPathString(path, redactor: redactor, what: what, parentKey: element.key) {
                    return problem
                }
            default:
                break
            }
        }
        return nil
    }

    /// `$lookup` / `$graphLookup` options that name fields without a `$` prefix.
    private static let fieldNameKeys: Set<String> = [
        "localField", "foreignField", "connectFromField", "connectToField",
    ]

    /// Only `$`-path values and operators (keys are output names or update targets here).
    private static func checkValues(
        _ value: BSONValue, redactor: Redactor, what: String, isNested: Bool = false, parentKey: String? = nil
    ) -> String? {
        guard !redactor.isEmpty else { return nil }
        switch value {
        case .string(let path):
            return checkPathString(path, redactor: redactor, what: what, parentKey: parentKey)
        case .document(let document):
            for element in document {
                // A literal key inside an expression (`{$mergeObjects: [..., {password: "guess"}]}`) builds a
                // document that can be compared against the real one.
                if !element.key.hasPrefix("$"), isNested, redactor.redacts(path: element.key) {
                    return redactedMessage(element.key, what: what)
                }
                if let problem =
                    checkOperator(element.key, value: element.value, redactor: redactor, what: what)
                    ?? checkValues(
                        element.value, redactor: redactor, what: what, isNested: true,
                        parentKey: element.key)
                {
                    return problem
                }
            }
            return nil
        case .array(let array):
            for element in array {
                if let problem = checkValues(
                    element.value, redactor: redactor, what: what, isNested: true, parentKey: nil)
                {
                    return problem
                }
            }
            return nil
        default:
            return nil
        }
    }

    private static func checkOperator(_ key: String, value: BSONValue, redactor: Redactor, what: String) -> String? {
        switch key {
        case "$jsonSchema":
            // Regex `patternProperties` can match redacted names the patterns can't see, making a value oracle.
            return "`\(what)` uses $jsonSchema, which could test redacted fields; agents can't use it."
        case "$arrayToObject", "$bsonSize":
            // `$arrayToObject` builds a redacted key without writing it; `$bsonSize` measures values it can't see.
            return "`\(what)` uses \(key), which could expose redacted fields; agents can't use it here."
        case "$objectToArray":
            return "`\(what)` uses $objectToArray, which would expose redacted fields; agents can't use it here."
        case "$getField", "$setField", "$unsetField":
            let field: BSONValue? =
                if case .document(let spec) = value { spec["field"] } else { value }
            guard case .string(let name)? = field else {
                return "`\(what)` uses \(key) with a computed field name; pass the name as a plain string."
            }
            return redactor.redacts(field: name) ? redactedMessage(name, what: what) : nil
        default:
            return nil
        }
    }

    /// System variables that never hold documents.
    private static let scalarVariables: Set<String> = ["NOW", "CLUSTER_TIME", "REMOVE", "KEEP", "PRUNE", "DESCEND"]

    /// Where a bare `$$ROOT`/`$$CURRENT`/`$$var` may appear: as a value that is only passed through to the output
    /// (`{v: "$$ROOT"}`, `$replaceWith`, `$push`), where result redaction applies. As an operand anywhere else
    /// (`$cmp`, `$eq`, `$lt`, …) it compares against the redacted values.
    private static let passThroughKeys: Set<String> = [
        "newRoot", "$replaceWith", "$push", "$addToSet", "$first", "$last", "$mergeObjects",
    ]

    private static func checkPathString(_ string: String, redactor: Redactor, what: String, parentKey: String?)
        -> String?
    {
        guard string.hasPrefix("$") else { return nil }
        let path: String
        if string.hasPrefix("$$") {
            // `$$ROOT.password`, `$$CURRENT.password`, `$$d.password` (a `$let`/`$map` variable): check the
            // path after the variable.
            let parts = string.dropFirst(2).split(separator: ".", maxSplits: 1)
            guard parts.count == 2 else {
                let variable = String(string.dropFirst(2))
                if scalarVariables.contains(variable) { return nil }
                if let parentKey, isPassThrough(parentKey) { return nil }
                return "`\(what)` compares or measures “\(string)” as a whole, which could expose redacted "
                    + "fields; refer to the fields you need instead."
            }
            path = String(parts[1])
        } else {
            path = String(string.dropFirst())
        }
        return redactor.redacts(path: path) ? redactedMessage(path, what: what) : nil
    }

    /// An output field name (`{v: "$$ROOT"}`) or a pass-through operator. `$mergeObjects` is listed because its
    /// literal operands are checked for redacted keys separately.
    private static func isPassThrough(_ key: String) -> Bool {
        if passThroughKeys.contains(key) { return true }
        return !key.hasPrefix("$") && Int(key) == nil
    }

    private static func redactedMessage(_ field: String, what: String) -> String {
        "`\(what)` refers to “\(field)”, a redacted field. Agents can't filter, sort, project or group on "
            + "redacted fields; the user can change the patterns in the connection's Agents settings."
    }
}

/// What the audit log keeps of a call's arguments, beyond what the redactor hides by key (MCP-40, MCP-03): values
/// under a dotted key with a redacted part (`{ "identity.ssn": … }`), the literals an expression puts next to a
/// redacted field (`{ $eq: ["$password", "…"] }`), query text that refers to one (`$password`), and a dashboard
/// build's filter values on redacted fields. Hiding too much costs little here; keeping a secret for 90 days doesn't.
enum AuditRedaction {
    @Sendable static func redact(_ arguments: JSONValue, redactor: Redactor) -> JSONValue {
        guard !redactor.isEmpty else { return arguments }
        return DashboardTools.hidingFilterValues(hidingFields(arguments, redactor: redactor), redactor: redactor)
    }

    private static let hidden = JSONValue.string(Redactor.placeholder)

    private static func hidingFields(_ value: JSONValue, redactor: Redactor) -> JSONValue {
        switch value {
        case .object(let object):
            let nextToRedacted = object.values.contains { refersToRedacted($0, redactor) }
            var result: [String: JSONValue] = [:]
            for (key, member) in object {
                if redactor.redacts(path: key) {
                    result[key] = hidden
                } else if nextToRedacted, fieldPath(member) == nil {
                    result[key] = hidingLiterals(member)
                } else {
                    result[key] = hidingFields(member, redactor: redactor)
                }
            }
            return .object(result)
        case .array(let array):
            let nextToRedacted = array.contains { refersToRedacted($0, redactor) }
            return .array(
                array.map { element in
                    nextToRedacted && fieldPath(element) == nil
                        ? hidingLiterals(element) : hidingFields(element, redactor: redactor)
                })
        case .string(let text):
            return fieldPath(value) == nil && mentionsRedactedField(text, redactor) ? hidden : value
        default:
            return value
        }
    }

    /// The field a `"$a.b"` (or `"$$ROOT.a.b"`, `"$$CURRENT.a.b"`) operand refers to; nil for anything else.
    private static func fieldPath(_ value: JSONValue) -> String? {
        guard case .string(let text) = value else { return nil }
        return fieldPath(text)
    }

    private static func fieldPath(_ token: some StringProtocol) -> String? {
        guard token.hasPrefix("$") else { return nil }
        let name = token.dropFirst()
        guard name.hasPrefix("$") else { return name.isEmpty ? nil : String(name) }
        for root in ["$ROOT.", "$CURRENT."] where name.hasPrefix(root) {
            return String(name.dropFirst(root.count))
        }
        return nil
    }

    private static func refersToRedacted(_ value: JSONValue, _ redactor: Redactor) -> Bool {
        fieldPath(value).map(redactor.redacts(path:)) ?? false
    }

    /// Whether text (a query's source) refers to a redacted field through a `$` operand.
    private static func mentionsRedactedField(_ text: String, _ redactor: Redactor) -> Bool {
        text.split(whereSeparator: { !($0.isLetter || $0.isNumber || "_.$".contains($0)) }).contains { token in
            fieldPath(token).map(redactor.redacts(path:)) ?? false
        }
    }

    private static func hidingLiterals(_ value: JSONValue) -> JSONValue {
        switch value {
        case .string, .int, .double, .bool: hidden
        case .array(let array): .array(array.map(hidingLiterals))
        case .object(let object): .object(object.mapValues(hidingLiterals))
        case .null: value
        }
    }
}
/// Removes anything that could identify the deployment or a credential from error text (MCP-36),
/// then applies field redaction to `key: value` pairs (MCP-34).
enum ErrorScrubber {
    static let hostPlaceholder = "[host]"

    /// Error text is cut to this many UTF-8 bytes, at a space, before it's scrubbed: agents need the gist, and an
    /// error can echo whatever a peer sent.
    static let maxTextLength = 16 * 1024

    // Each pattern takes time in proportion to the text: none can start inside a run it would read to the end again.
    // A user name starts where neither a user-name character nor one followed by `:` precedes it (a match from there
    // would have started earlier anyway), and DNS labels are at most 63 characters.
    private static let expressions: [NSRegularExpression] = [
        // mongodb:// and mongodb+srv:// URIs (credentials included).
        #"mongodb(?:\+srv)?://[^\s"'<>]+"#,
        // user:password@ fragments of any URI.
        #"(?<![A-Za-z0-9._%+\-])(?<![A-Za-z0-9._%+\-]:)[A-Za-z0-9._%+\-]++:[^\s@/]++@"#,
        // host:port (`_` too: internal names use it, and a match starting after it would leave the label behind).
        #"\b[A-Za-z0-9_](?:[A-Za-z0-9_\-]{0,61}[A-Za-z0-9_])?(?:\.[A-Za-z0-9_\-]{1,63}){0,127}:\d{2,5}\b"#,
        // IPv4 addresses.
        #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#,
        // Bracketed IPv6 addresses.
        #"\[[0-9A-Fa-f:.]+\](?::\d{2,5})?"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    /// A home folder in a file path (`/Users/<name>`, or as a `file://` URL), which names the Mac's user. The rest of
    /// the path stays: it says which file, not whose.
    private static let homeFolder = try? NSRegularExpression(pattern: #"(?:file://)?/Users/[^/\s"'<>“”‘’]++"#)

    static func scrub(_ text: String, hosts: [String], redactor: Redactor) -> String {
        var result = cut(text)
        if let homeFolder {
            let range = NSRange(location: 0, length: (result as NSString).length)
            result = homeFolder.stringByReplacingMatches(in: result, range: range, withTemplate: "~")
        }
        // The connection's own hosts first, whole: a pattern that matched part of one would leave the rest unmatched.
        for host in hosts.sorted(by: { $0.count > $1.count }) where host.count >= 3 {
            result = result.replacingOccurrences(of: host, with: hostPlaceholder, options: .caseInsensitive)
        }
        for expression in expressions {
            let range = NSRange(location: 0, length: (result as NSString).length)
            result = expression.stringByReplacingMatches(
                in: result, range: range, withTemplate: NSRegularExpression.escapedTemplate(for: hostPlaceholder))
        }
        return redactor.scrub(result)
    }

    /// `text` cut to at most `maxTextLength` UTF-8 bytes after its last whole word, so no part of a credential is left
    /// at the end for the patterns to miss.
    static func cut(_ text: String) -> String {
        guard text.utf8.count > maxTextLength else { return text }
        let kept = String(decoding: text.utf8.prefix(maxTextLength), as: UTF8.self)
        let words = kept.lastIndex(where: \.isWhitespace).map { kept[..<$0] } ?? ""
        return words + " …"
    }
}
