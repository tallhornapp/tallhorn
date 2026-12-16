import BSONCore
import BisonDomain
import BisonDriver
import Foundation
import MCPCore
import MCPPolicy
import MCPWire

/// Documents after redaction and the per-result budget (MCP-32, MCP-34).
struct ShapedDocuments: Sendable {
    /// Relaxed Extended JSON, parsed for `structuredContent` (key order is lost there).
    var json: [JSONValue] = []
    /// The same documents as one Extended JSON array, in their original key order.
    var text = "[]"
    /// Documents consumed from the input (an oversized one counts; it is replaced by a note).
    var consumed = 0
    /// Whether the budget stopped before the input ran out.
    var cutByBudget = false
}

enum ResultShaper {
    /// Redacts `documents`, renders them and keeps as many as fit `caps`.
    static func shape(_ documents: [BSONDocument], redactor: Redactor, caps: ResultCaps) -> ShapedDocuments {
        var shaped = ShapedDocuments()
        var texts: [String] = []
        var characters = 2
        var bytes = 2
        for document in documents {
            var text = EJSONText.string(redactor.redact(document))
            var cost = (characters: text.count + 2, bytes: text.utf8.count + 2)
            let fits = characters + cost.characters <= caps.maxCharacters && bytes + cost.bytes <= caps.maxBytes
            if !fits {
                guard texts.isEmpty else {
                    shaped.cutByBudget = true
                    break
                }
                // A single document larger than the whole budget: say so and move past it.
                text = oversizedNote(for: document, characters: text.count, caps: caps)
                cost = (text.count + 2, text.utf8.count + 2)
            }
            characters += cost.characters
            bytes += cost.bytes
            texts.append(text)
            // A document nested past what JSON parsing accepts stays an object (the schema says documents are), with a
            // note; its text is still in the wrapped copy.
            shaped.json.append(
                (try? JSONValue.parse(text)) ?? [
                    "_tallhorn_omitted": "This document nests too deeply to show as structured JSON; see the text copy."
                ])
            shaped.consumed += 1
        }
        shaped.text = texts.isEmpty ? "[]" : "[\n" + texts.joined(separator: ",\n") + "\n]"
        return shaped
    }

    static func oversizedNote(for document: BSONDocument, characters: Int, caps: ResultCaps) -> String {
        var elements: [(String, BSONValue)] = []
        if let id = document["_id"] { elements.append(("_id", id)) }
        elements.append(
            (
                "_tallhorn_omitted",
                .string(
                    "This document is \(characters) characters, more than the \(caps.maxCharacters)-character result "
                        + "budget. Use a projection to fetch fewer fields.")
            ))
        return EJSONText.string((try? BSONDocument(elements)) ?? [:])
    }

    /// A result whose text holds the metadata plus the documents wrapped as untrusted data (MCP-33).
    static func dataResult(structured: JSONValue, documentsKey: String, documentsText: String) -> ToolResult {
        var metadata = structured.objectValue ?? [:]
        let count = metadata[documentsKey]?.arrayValue?.count ?? 0
        metadata[documentsKey] = nil
        let header = JSONValue.object(metadata).jsonText
        let body = UntrustedData.wrap(documentsText)
        // "1 document", "2 documents" (keys are plural nouns such as documents and values).
        let noun = count == 1 && documentsKey.hasSuffix("s") ? String(documentsKey.dropLast()) : documentsKey
        let text = "\(header)\n\(count) \(noun) (Extended JSON, original field order):\n\(body)"
        return ToolResult(content: [.text(text)], structuredContent: structured)
    }

    /// A structured result whose text copy is wrapped as untrusted (schema examples, selections).
    static func wrappedStructured(_ structured: JSONValue) -> ToolResult {
        ToolResult(content: [.text(UntrustedData.wrap(structured.jsonText))], structuredContent: structured)
    }

    /// One BSON value as JSON (relaxed Extended JSON).
    static func json(_ value: BSONValue) -> JSONValue {
        let text = EJSONText.string(value)
        return (try? JSONValue.parse(text)) ?? .string(text)
    }

    static func json(_ document: BSONDocument) -> JSONValue {
        json(.document(document))
    }

    /// A count as agents at this level may see it (MCP-35).
    static func count(_ value: Int64, level: AgentLevel) -> JSONValue {
        level >= .read ? .int(value) : .string(CountBucket(count: value).label)
    }
}
