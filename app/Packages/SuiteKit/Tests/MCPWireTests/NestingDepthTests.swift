import Foundation
import SuiteTestSupport
import Testing

@testable import MCPWire

/// A tools/call body whose `arguments.value` nests `depth` arrays or objects (the envelope adds three levels).
private func nestedBody(depth: Int, objects: Bool) -> Data {
    let open = objects ? #"{"a":"# : "["
    let close = objects ? "}" : "]"
    let inner = String(repeating: open, count: depth) + "1" + String(repeating: close, count: depth)
    return Data(
        #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"t","arguments":{"value":\#(inner)}}}"#.utf8)
}

/// Decodes on the cooperative pool, whose threads have the small stacks peer input is decoded on.
private func decodeInTask(_ data: Data) async -> Result<JSONRPCMessage, JSONRPCError> {
    await Task { () -> Result<JSONRPCMessage, JSONRPCError> in
        do throws(JSONRPCError) {
            return .success(try JSONRPCMessage.decode(data))
        } catch {
            return .failure(error)
        }
    }.value
}

@Test(
    "a 1,000-deep object or array is a parse error, not a crash, when decoded in a Task", .spec("MCP-12"),
    arguments: [true, false])
func deepBodiesAreParseErrors(objects: Bool) async throws {
    // 400 levels used to overflow a cooperative-pool stack; 1,000 is past every decoder's own limit.
    for depth in [400, 1_000] {
        let result = await decodeInTask(nestedBody(depth: depth, objects: objects))
        guard case .failure(let error) = result else {
            Issue.record("depth \(depth) decoded")
            continue
        }
        #expect(error.code == JSONRPCError.parseErrorCode)
    }
    #expect(throws: JSONParseError.self) { try JSONValue.parse(nestedBody(depth: 1_000, objects: objects)) }
}

@Test("bodies up to the nesting limit decode; one level more doesn't", .spec("MCP-12"), arguments: [true, false])
func nestingLimitIsExact(objects: Bool) async throws {
    // The envelope (message, params, arguments) is three levels.
    let deepest = JSONValue.maxNestingDepth - 3
    guard case .success(let message) = await decodeInTask(nestedBody(depth: deepest, objects: objects)) else {
        Issue.record("a body at the limit was refused")
        return
    }
    #expect(message.method == "tools/call")
    let refused = await decodeInTask(nestedBody(depth: deepest + 1, objects: objects))
    #expect((try? refused.get()) == nil)
    #expect(JSONValue.maxNestingDepth >= 100)
}

@Test("brackets inside strings and escaped quotes don't count as nesting")
func stringsDontCount() throws {
    let brackets = String(repeating: "[", count: 500)
    let text = #"{"jsonrpc":"2.0","id":1,"method":"m","params":{"s":"\#(brackets) \" \\\" \#(brackets)"}}"#
    let message = try JSONRPCMessage.decode(Data(text.utf8))
    #expect(message.params?["s"]?.stringValue?.count == 1_000 + 6)
    // A stray closer can't lower the count and let deeper nesting through.
    let tricky = Data((String(repeating: "]", count: 300) + String(repeating: "[", count: 200)).utf8)
    #expect(JSONValue.nestsTooDeeply(tricky, limit: JSONValue.maxNestingDepth))
}

@Test("JSON in UTF-16 is refused: its bytes can hide brackets from the depth check")
func utf16IsRefused() throws {
    let text = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#
    var utf16 = Data()
    for unit in text.utf16 { utf16.append(contentsOf: [UInt8(unit & 0xFF), UInt8(unit >> 8)]) }
    #expect(throws: JSONRPCError.self) { try JSONRPCMessage.decode(utf16) }
    #expect(throws: JSONParseError.self) { try JSONValue.parse(utf16) }
    #expect((try? JSONRPCMessage.decode(Data(text.utf8))) != nil)
}

@Test("other decoders of JSONValue stop at the nesting limit too")
func codableGuard() throws {
    let deep =
        String(repeating: "[", count: JSONValue.maxNestingDepth + 2)
        + String(repeating: "]", count: JSONValue.maxNestingDepth + 2)
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(JSONValue.self, from: Data(deep.utf8)) }
    let fine = String(repeating: "[", count: 10) + String(repeating: "]", count: 10)
    #expect((try? JSONDecoder().decode(JSONValue.self, from: Data(fine.utf8))) != nil)
}
