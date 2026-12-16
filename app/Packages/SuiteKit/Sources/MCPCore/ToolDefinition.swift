import Foundation
import MCPWire

/// Behaviour hints published with a tool. Clients use them for UI; they are never trusted for policy.
public struct ToolAnnotations: Sendable, Hashable {
    public var readOnlyHint: Bool?
    public var destructiveHint: Bool?
    public var idempotentHint: Bool?
    public var openWorldHint: Bool?

    public init(
        readOnlyHint: Bool? = nil, destructiveHint: Bool? = nil, idempotentHint: Bool? = nil,
        openWorldHint: Bool? = nil
    ) {
        self.readOnlyHint = readOnlyHint
        self.destructiveHint = destructiveHint
        self.idempotentHint = idempotentHint
        self.openWorldHint = openWorldHint
    }

    /// A read-only, idempotent, closed-world tool.
    public static let readOnly = ToolAnnotations(
        readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)

    public var jsonValue: JSONValue {
        var object: [String: JSONValue] = [:]
        if let readOnlyHint { object["readOnlyHint"] = .bool(readOnlyHint) }
        if let destructiveHint { object["destructiveHint"] = .bool(destructiveHint) }
        if let idempotentHint { object["idempotentHint"] = .bool(idempotentHint) }
        if let openWorldHint { object["openWorldHint"] = .bool(openWorldHint) }
        return .object(object)
    }
}

/// Everything a client learns about a tool from `tools/list`.
public struct ToolDefinition: Sendable, Hashable {
    /// Claude Code truncates longer descriptions, so the registry rejects them.
    public static let maxDescriptionLength = 2048
    /// The MCP limit on tool names.
    public static let maxNameLength = 128

    public var name: String
    public var title: String?
    public var description: String
    /// Must be an object schema. Arguments are validated against it before the handler runs.
    public var inputSchema: JSONSchema
    /// When present, results should carry conforming `structuredContent` (errors included).
    public var outputSchema: JSONSchema?
    public var annotations: ToolAnnotations?
    /// Published as the tool's `_meta` (for example `anthropic/maxResultSizeChars`).
    public var meta: [String: JSONValue]

    public init(
        name: String, title: String? = nil, description: String, inputSchema: JSONSchema = .object(),
        outputSchema: JSONSchema? = nil, annotations: ToolAnnotations? = nil, meta: [String: JSONValue] = [:]
    ) {
        self.name = name
        self.title = title
        self.description = description
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.annotations = annotations
        self.meta = meta
    }

    /// Checks the definition against MCP's and the clients' constraints.
    public func validate() throws(ToolRegistryError) {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        guard !name.isEmpty, name.count <= Self.maxNameLength, name.allSatisfy(allowed.contains) else {
            throw .invalidName(name)
        }
        guard description.count <= Self.maxDescriptionLength else {
            throw .descriptionTooLong(name: name, length: description.count)
        }
        guard inputSchema.types == [.object] else { throw .inputSchemaNotObject(name) }
    }

    /// The definition as it appears in `tools/list`.
    public var jsonValue: JSONValue {
        var object: [String: JSONValue] = [
            "name": .string(name),
            "description": .string(description),
            "inputSchema": inputSchema.jsonValue,
        ]
        if let title { object["title"] = .string(title) }
        if let outputSchema { object["outputSchema"] = outputSchema.jsonValue }
        if let annotations {
            var value = annotations.jsonValue.objectValue ?? [:]
            if let title { value["title"] = .string(title) }
            object["annotations"] = .object(value)
        }
        if !meta.isEmpty { object[MCPMeta.memberName] = .object(meta) }
        return .object(object)
    }
}

/// Why a tool couldn't be registered.
public enum ToolRegistryError: Error, Sendable, Hashable {
    case invalidName(String)
    case descriptionTooLong(name: String, length: Int)
    case inputSchemaNotObject(String)
    case duplicateName(String)
}
