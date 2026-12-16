import Foundation
import MCPWire
import Testing

@Test("serialization is compact, key-sorted and keeps integers apart from doubles")
func serializationShape() throws {
    let value: JSONValue = ["b": 1, "a": [1.5, 2.0, true, nil], "c": ["z": "x", "y": -3]]
    #expect(value.jsonText == #"{"a":[1.5,2.0,true,null],"b":1,"c":{"y":-3,"z":"x"}}"#)
    #expect(String(decoding: value.serialized(), as: UTF8.self) == value.jsonText)
    let reparsed = try JSONValue.parse(value.jsonText)
    #expect(reparsed["b"] == .int(1))
    #expect(reparsed["a"]?.arrayValue?[0] == .double(1.5))
}

@Test("strings are escaped so a message never contains a raw newline")
func stringEscaping() throws {
    let text = "quote\" slash\\ nl\n cr\r tab\t bell\u{07} ls\u{2028} ps\u{2029} ünï 🦬 /"
    let json = JSONValue.string(text).jsonText
    #expect(!json.contains("\n") && !json.contains("\r"))
    #expect(json.contains("\\u0007") && json.contains("\\u2028") && json.contains("\\u2029"))
    #expect(json.contains("🦬") && json.contains("/"))
    #expect(try JSONValue.parse(json) == .string(text))
}

@Test("non-finite and huge doubles still produce valid JSON")
func doubleFormatting() throws {
    #expect(JSONValue.double(.nan).jsonText == "null")
    #expect(JSONValue.double(.infinity).jsonText == "null")
    #expect(JSONValue.double(-2).jsonText == "-2.0")
    #expect(JSONValue.double(1e20).jsonText == "1e+20")
    #expect(JSONValue.double(0.25).jsonText == "0.25")
    #expect(try JSONValue.parse(JSONValue.double(1e20).jsonText).doubleValue == 1e20)
    #expect(JSONValue.int(Int64.min).jsonText == "-9223372036854775808")
}

@Test("parse rejects malformed text")
func parseErrors() {
    #expect(throws: JSONParseError.self) { try JSONValue.parse("{nope") }
    #expect(throws: JSONParseError.self) { try JSONValue.parse(Data([0xFF])) }
    #expect(JSONParseError(message: "x").message == "x")
}

@Test("typed accessors return nil for other cases")
func accessors() {
    #expect(JSONValue.bool(true).boolValue == true)
    #expect(JSONValue.int(1).boolValue == nil)
    #expect(JSONValue.int(2).doubleValue == 2)
    #expect(JSONValue.double(2.5).doubleValue == 2.5)
    #expect(JSONValue.string("2").doubleValue == nil)
    #expect(JSONValue.array([1]).arrayValue == [1])
    #expect(JSONValue.null.arrayValue == nil)
    #expect(JSONValue.null.isNull && !JSONValue.int(0).isNull)
    let names: [JSONValue: String] = [
        nil: "null", true: "boolean", 1: "integer", 1.5: "number", "s": "string", [1]: "array", ["k": 1]: "object",
    ]
    for (value, name) in names { #expect(value.typeName == name) }
}

@Test("_meta can be peeked and stamped without disturbing other params")
func metaPeekAndStamp() {
    let params: JSONValue = ["name": "find", "_meta": ["progressToken": 7, "keep": true]]
    #expect(MCPMeta.peek(params)["progressToken"] == 7)
    #expect(MCPMeta.peek(MCPMeta.progressTokenKey, in: params) == 7)
    #expect(MCPMeta.peek(nil).isEmpty)
    #expect(MCPMeta.peek(["_meta": "not an object"]).isEmpty)

    let stamped = MCPMeta.stamp(params, with: [MCPMeta.protocolVersionKey: "2026-07-28", "keep": false])
    #expect(stamped["name"] == "find")
    #expect(stamped["_meta"]?["progressToken"] == 7)
    #expect(stamped["_meta"]?["keep"] == false)
    #expect(MCPMeta.peek(MCPMeta.protocolVersionKey, in: stamped) == "2026-07-28")
    #expect(MCPMeta.stamp(nil, with: ["a": 1]) == ["_meta": ["a": 1]])
    #expect(MCPMeta.stamp(.string("x"), with: [:]) == ["_meta": [:]])
}

@Test("messages expose id, method and params")
func messageAccessors() {
    let request = JSONRPCMessage.request(id: .int(1), method: "tools/list", params: ["a": 1])
    #expect(request.id == .int(1) && request.method == "tools/list" && request.params == ["a": 1])
    let notification = JSONRPCMessage.notification(method: "n", params: nil)
    #expect(notification.id == nil && notification.method == "n" && notification.params == nil)
    let response = JSONRPCMessage.response(id: .string("r"), result: [:])
    #expect(response.id == .string("r") && response.method == nil && response.params == nil)
    let error = JSONRPCMessage.error(id: nil, error: JSONRPCError(code: -1, message: "m"))
    #expect(error.id == nil && error.method == nil)
    #expect(JSONRPCID(json: 3) == .int(3))
    #expect(JSONRPCID(json: "x") == .string("x"))
    #expect(JSONRPCID(json: 1.5) == nil)
    #expect(JSONRPCID.string("x").json == "x")
    #expect(JSONRPCError.headerMismatchCode == -32020 && JSONRPCError.unsupportedProtocolVersionCode == -32022)
}
