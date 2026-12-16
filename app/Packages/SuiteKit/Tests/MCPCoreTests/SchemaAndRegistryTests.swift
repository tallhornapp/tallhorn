import Foundation
import MCPCore
import MCPWire
import Synchronization
import Testing

private let findSchema = JSONSchema.object(
    [
        "connection": .string(minLength: 1),
        "view": .string(enum: ["documents", "schema"]),
        "limit": .integer(minimum: 1, maximum: 500),
        "ratio": .number(minimum: 0, maximum: 1.5),
        "execute": .boolean(),
        "ids": .array(of: .string(maxLength: 3), minItems: 1, maxItems: 2),
        "filter": .any(description: "EJSON filter"),
        "find": .object(["limit": .integer()], required: ["limit"]),
        "note": JSONSchema(types: [.string, .null]),
    ],
    required: ["connection"])

@Test(
    "schema validation reports every violation with its path",
    arguments: [
        (["connection": "c"], []),
        (["connection": "c", "filter": ["$gt": 1], "note": nil, "ratio": 1, "limit": 3.0], []),
        ([:], ["`connection` is required"]),
        (["connection": ""], ["`connection` must have at least 1 characters"]),
        (["connection": 1], ["`connection` must be a string, not integer"]),
        (["connection": "c", "view": "graph"], [#"`view` must be one of: "documents", "schema""#]),
        (["connection": "c", "limit": 0], ["`limit` must be at least 1"]),
        (["connection": "c", "limit": 1.5], ["`limit` must be an integer, not number"]),
        (["connection": "c", "ratio": 2], ["`ratio` must be at most 1.5"]),
        (["connection": "c", "execute": "yes"], ["`execute` must be a boolean, not string"]),
        (["connection": "c", "ids": []], ["`ids` must have at least 1 items"]),
        (["connection": "c", "ids": ["a", "b", "c"]], ["`ids` must have at most 2 items"]),
        (["connection": "c", "ids": ["abcd"]], ["`ids[0]` must have at most 3 characters"]),
        (["connection": "c", "find": [:]], ["`find.limit` is required"]),
        (["connection": "c", "find": ["limit": 1, "x": 1]], ["`find.x` is not a recognised argument"]),
        (["connection": "c", "note": 1], ["`note` must be a null or string, not integer"]),
    ] as [(JSONValue, [String])])
func schemaValidation(value: JSONValue, expected: [String]) {
    #expect(findSchema.validate(value).map(\.description) == expected)
}

@Test("validation stops at the limit and describes root problems without a path")
func schemaLimits() {
    let schema = JSONSchema.object(["a": .string(), "b": .string(), "c": .string()], required: ["a", "b", "c"])
    #expect(schema.validate([:], limit: 2).count == 2)
    #expect(schema.validate(["x": 1, "y": 2], limit: 4).count == 4)
    #expect(schema.validate(["a": 1, "b": 1, "c": 1], limit: 1).count == 1)
    #expect(schema.validate([1]).map(\.description) == ["must be an object, not array"])
    #expect(JSONSchema.any().validate([1, "x"]).isEmpty)
    #expect(JSONSchema.integer().validate(.double(.infinity)).count == 1)
    let open = JSONSchema.object(additionalProperties: nil)
    #expect(open.validate(["anything": true]).isEmpty)
}

@Test("schemas render to JSON Schema")
func schemaRendering() {
    #expect(
        JSONSchema.object(["n": .integer(description: "count", minimum: 1, maximum: 5)], required: ["n"]).jsonValue
            == [
                "type": "object", "additionalProperties": false, "required": ["n"],
                "properties": ["n": ["type": "integer", "description": "count", "minimum": 1, "maximum": 5]],
            ])
    #expect(JSONSchema.object().jsonValue == ["type": "object", "properties": [:], "additionalProperties": false])
    #expect(
        JSONSchema.array(of: .string(minLength: 1, maxLength: 2), description: "d", minItems: 0, maxItems: 3)
            .jsonValue
            == [
                "type": "array", "description": "d", "minItems": 0, "maxItems": 3,
                "items": ["type": "string", "minLength": 1, "maxLength": 2],
            ])
    #expect(JSONSchema.number(minimum: 0.5).jsonValue == ["type": "number", "minimum": 0.5])
    #expect(
        JSONSchema(types: [.string, .null], extra: ["format": "date-time"]).jsonValue == [
            "type": ["null", "string"], "format": "date-time",
        ])
    #expect(JSONSchema.string(enum: ["a"]).jsonValue == ["type": "string", "enum": ["a"]])
    #expect(JSONSchema.boolean(description: "b").jsonValue == ["type": "boolean", "description": "b"])
    var schema = JSONSchema.array()
    schema.items = .integer()
    #expect(schema.items == .integer())
    schema.items = nil
    #expect(schema.items == nil)
    #expect(SchemaViolation(path: "", message: "m").description == "m")
}

private func tool(_ name: String, description: String = "d", schema: JSONSchema = .object()) -> ClosureTool {
    ClosureTool(ToolDefinition(name: name, description: description, inputSchema: schema)) { _, _ in .text(name) }
}

@Test("registration validates names, description length and the input schema, atomically")
func registration() throws {
    let registry = ToolRegistry()
    #expect(throws: ToolRegistryError.invalidName("bad name")) { try registry.register(tool("bad name")) }
    #expect(throws: ToolRegistryError.invalidName("")) { try registry.register(tool("")) }
    #expect(throws: ToolRegistryError.invalidName(String(repeating: "a", count: 129))) {
        try registry.register(tool(String(repeating: "a", count: 129)))
    }
    let long = String(repeating: "x", count: 2049)
    #expect(throws: ToolRegistryError.descriptionTooLong(name: "t", length: 2049)) {
        try registry.register(tool("t", description: long))
    }
    #expect(throws: ToolRegistryError.inputSchemaNotObject("t")) {
        try registry.register(tool("t", schema: .string()))
    }
    try registry.register(tool("b.1-x"))
    #expect(throws: ToolRegistryError.duplicateName("b.1-x")) { try registry.register([tool("a"), tool("b.1-x")]) }
    #expect(throws: ToolRegistryError.duplicateName("z")) { try registry.register([tool("z"), tool("z")]) }
    #expect(registry.definitions.map(\.name) == ["b.1-x"])
    try registry.register(tool("t", description: String(repeating: "x", count: 2048)))
    #expect(registry.definitions.map(\.name) == ["b.1-x", "t"])
    #expect(registry.tool(named: "t")?.definition.name == "t")
    #expect(registry.tool(named: "missing") == nil)
}

@Test("observers hear about every change until removed")
func registryObservers() throws {
    let registry = ToolRegistry()
    let emitted = Emitted()
    let id = registry.addObserver { Task { await emitted.emit(.notification(method: "changed", params: nil)) } }
    let counter = Counter()
    let second = registry.addObserver { counter.increment() }
    try registry.register(tool("a"))
    try registry.register([])
    registry.unregister("a")
    registry.unregister("a")
    #expect(counter.value == 2)
    registry.removeObserver(second)
    registry.removeObserver(id)
    try registry.register(tool("b"))
    #expect(counter.value == 2)
}

@Test("definitions render title, annotations, output schema and _meta")
func definitionRendering() {
    let definition = ToolDefinition(
        name: "t", title: "T", description: "d", outputSchema: .object(["n": .integer()]),
        annotations: ToolAnnotations(destructiveHint: true), meta: ["k": 1])
    let json = definition.jsonValue
    #expect(json["title"] == "T")
    #expect(json["annotations"] == ["destructiveHint": true, "title": "T"])
    #expect(json["outputSchema"]?["type"] == "object")
    #expect(json["_meta"] == ["k": 1])
    let bare = ToolDefinition(name: "b", description: "d").jsonValue
    #expect(bare["title"] == nil && bare["annotations"] == nil && bare["outputSchema"] == nil && bare["_meta"] == nil)
    #expect(
        ToolAnnotations.readOnly.jsonValue == [
            "readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false,
        ])
}

final class Counter: Sendable {
    private let count = Mutex(0)
    func increment() { count.withLock { $0 += 1 } }
    var value: Int { count.withLock { $0 } }
}
