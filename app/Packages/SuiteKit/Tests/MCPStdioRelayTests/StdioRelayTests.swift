import Foundation
import MCPStdioRelay
import MCPWire
import Testing

private let relay = StdioRelay(appName: "Tallhorn")

@Test("requests get an actionable 'not available yet' error with the same id")
func requestGetsUnavailableError() throws {
    let reply = try #require(relay.reply(toLine: #"{"jsonrpc":"2.0","id":4,"method":"tools/list"}"#))
    let message = try JSONRPCMessage.decode(Data(reply.utf8))
    guard case .error(let id, let error) = message else {
        Issue.record("expected an error response, got \(message)")
        return
    }
    #expect(id == .int(4))
    #expect(error.code == StdioRelay.unavailableCode)
    #expect(error.message.contains("Tallhorn"))
}

@Test("notifications and blank lines get no reply")
func noReplyForNotifications() {
    #expect(relay.reply(toLine: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == nil)
    #expect(relay.reply(toLine: "   ") == nil)
    #expect(relay.reply(toLine: #"{"jsonrpc":"2.0","id":1,"result":{}}"#) == nil)
}

@Test("garbage gets a parse error with a null id")
func garbageGetsParseError() throws {
    let reply = try #require(relay.reply(toLine: "{nope"))
    #expect(reply.contains(#""id":null"#))
    #expect(reply.contains("-32700"))
}

@Test("run() answers every request line until EOF, including a final line without a newline")
func runLoop() throws {
    let input = Pipe()
    let output = Pipe()
    let lines = [
        #"{"jsonrpc":"2.0","id":1,"method":"initialize"}"#,
        #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
        #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
    ]
    input.fileHandleForWriting.write(Data((lines.joined(separator: "\n") + "\n").utf8))
    input.fileHandleForWriting.write(Data(#"{"jsonrpc":"2.0","id":3,"method":"ping"}"#.utf8))
    try input.fileHandleForWriting.close()

    relay.run(input: input.fileHandleForReading, output: output.fileHandleForWriting)
    try output.fileHandleForWriting.close()

    let replies = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .split(separator: "\n")
    #expect(replies.count == 3)
    #expect(replies[0].contains(#""id":1"#))
    #expect(replies[1].contains(#""id":2"#))
    #expect(replies[2].contains(#""id":3"#))
}
