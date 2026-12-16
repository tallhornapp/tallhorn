import Foundation
import MCPWire
import Testing

private func decode(_ json: String) throws(JSONRPCError) -> JSONRPCMessage {
    try JSONRPCMessage.decode(Data(json.utf8))
}

@Test("JSONValue keeps integers and doubles apart through a round trip")
func jsonValueRoundTrip() throws {
    let value: JSONValue = ["limit": 50, "ratio": 0.5, "name": "orders", "on": true, "none": nil, "list": [1, "a"]]
    let data = try JSONEncoder().encode(value)
    let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
    #expect(decoded == value)
    #expect(decoded["limit"] == .int(50))
    #expect(decoded["ratio"] == .double(0.5))
    #expect(decoded["limit"]?.intValue == 50)
    #expect(decoded["name"]?.stringValue == "orders")
    #expect(decoded.objectValue?.count == 6)
    #expect(JSONValue.int(1)["x"] == nil)
    #expect(JSONValue.int(1).stringValue == nil && JSONValue.string("a").intValue == nil)
    #expect(JSONValue.null.objectValue == nil)
}

@Test("requests, notifications, responses and errors are recognised")
func decodeKinds() throws {
    #expect(
        try decode(#"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}"#)
            == .request(id: .int(1), method: "tools/list", params: [:]))
    #expect(
        try decode(#"{"jsonrpc":"2.0","id":"a","method":"ping"}"#)
            == .request(id: .string("a"), method: "ping", params: nil))
    #expect(
        try decode(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
            == .notification(method: "notifications/initialized", params: nil))
    #expect(
        try decode(#"{"jsonrpc":"2.0","id":2,"result":{"ok":true}}"#)
            == .response(id: .int(2), result: ["ok": true]))
    #expect(
        try decode(#"{"jsonrpc":"2.0","id":3,"error":{"code":-32601,"message":"nope"}}"#)
            == .error(id: .int(3), error: JSONRPCError(code: -32601, message: "nope")))
}

@Test(
    "malformed input maps to the right JSON-RPC error codes",
    arguments: [
        ("not json", JSONRPCError.parseErrorCode),
        (#"{"id":1,"method":"x"}"#, JSONRPCError.invalidRequestCode),
        (#"[1,2]"#, JSONRPCError.invalidRequestCode),
        (#"{"jsonrpc":"2.0","id":1}"#, JSONRPCError.invalidRequestCode),
        (#"{"jsonrpc":"2.0","id":1,"error":{"message":"missing code"}}"#, JSONRPCError.invalidRequestCode),
    ])
func decodeErrors(json: String, code: Int) {
    #expect(throws: JSONRPCError.self) { try decode(json) }
    do { _ = try decode(json) } catch { #expect(error.code == code) }
}

@Test("messages encode to single-line JSON with sorted keys")
func encoding() throws {
    let request = JSONRPCMessage.request(id: .int(7), method: "tools/call", params: ["name": "find"])
    let text = String(decoding: request.encoded(), as: UTF8.self)
    #expect(text == #"{"id":7,"jsonrpc":"2.0","method":"tools/call","params":{"name":"find"}}"#)
    #expect(!text.contains("\n"))

    for message: JSONRPCMessage in [
        request,
        .notification(method: "notifications/cancelled", params: ["requestId": 7]),
        .notification(method: "ping", params: nil),
        .response(id: .string("x"), result: ["ok": true]),
        .error(id: .int(1), error: JSONRPCError(code: -32602, message: "bad", data: ["field": "limit"])),
        .error(id: nil, error: JSONRPCError(code: -32700, message: "Parse error")),
    ] {
        let roundTripped = try JSONRPCMessage.decode(message.encoded())
        if case .error(nil, let error) = message {
            // A null id round-trips as "no id".
            #expect(roundTripped == .error(id: nil, error: error))
        } else {
            #expect(roundTripped == message)
        }
    }
}
