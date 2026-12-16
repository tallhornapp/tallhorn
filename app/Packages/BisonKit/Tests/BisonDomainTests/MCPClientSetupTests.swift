import BisonDomain
import Foundation
import SuiteTestSupport
import Testing

private let serverURL = URL(string: "http://127.0.0.1:43210/mcp")!
private let token = "s3cr3t-TOKEN_abcdef"

private func makeSetup(name: String = "bison", token: String = token) throws -> MCPClientSetup {
    try MCPClientSetup(serverURL: serverURL, token: token, serverName: name)
}

private func artifact(_ client: MCPClient, _ kind: MCPSetupArtifact.Kind, _ setup: MCPClientSetup) throws
    -> MCPSetupArtifact
{
    try #require(setup.guide(for: client).artifacts.first { $0.kind == kind })
}

private func queryValue(_ name: String, in link: String) throws -> String {
    let components = try #require(URLComponents(string: link))
    return try #require(components.queryItems?.first { $0.name == name }?.value)
}

// MARK: - Per-client artifacts

@Test("Claude Code gets a shell-quoted `claude mcp add --transport http` command", .spec("MCP-14"))
func claudeCodeCommand() throws {
    let command = try artifact(.claudeCode, .command, makeSetup())
    #expect(
        command.text
            == "claude mcp add --transport http --scope user bison http://127.0.0.1:43210/mcp --header 'Authorization: Bearer s3cr3t-TOKEN_abcdef'"
    )
    #expect(command.targetPath == nil && !command.instructions.isEmpty)
}

@Test("Claude Desktop gets an mcp-remote bridge entry and a note explaining why", .spec("MCP-14"))
func claudeDesktopSnippet() throws {
    let guide = try makeSetup().guide(for: .claudeDesktop)
    let snippet = try artifact(.claudeDesktop, .fileSnippet, makeSetup())
    #expect(
        snippet.text == """
            {
              "mcpServers": {
                "bison": {
                  "command": "npx",
                  "args": [
                    "-y",
                    "mcp-remote",
                    "http://127.0.0.1:43210/mcp",
                    "--header",
                    "Authorization:${TALLHORN_MCP_AUTHORIZATION}",
                    "--allow-http"
                  ],
                  "env": {
                    "TALLHORN_MCP_AUTHORIZATION": "Bearer s3cr3t-TOKEN_abcdef"
                  }
                }
              }
            }

            """)
    #expect(snippet.targetPath == "~/Library/Application Support/Claude/claude_desktop_config.json")
    #expect(guide.note?.contains("mcp-remote") == true && guide.isAvailableInMVP)
}

@Test("Cursor gets a base64 install deeplink and an mcp.json snippet with a url and header", .spec("MCP-14"))
func cursorArtifacts() throws {
    let link = try artifact(.cursor, .deeplink, makeSetup())
    #expect(link.text.hasPrefix("cursor://anysphere.cursor-deeplink/mcp/install?name=bison&config="))
    let config = try queryValue("config", in: link.text)
    let json = try #require(Data(base64Encoded: config)).utf8String
    #expect(json == #"{"url":"http://127.0.0.1:43210/mcp","headers":{"Authorization":"Bearer s3cr3t-TOKEN_abcdef"}}"#)
    // base64 `+`, `/` and `=` are percent-encoded so no decoder reads `+` as a space.
    let rawConfig = try #require(link.text.split(separator: "config=").last)
    #expect(!rawConfig.contains("+") && !rawConfig.contains("/") && !rawConfig.contains("="))

    let snippet = try artifact(.cursor, .fileSnippet, makeSetup())
    #expect(snippet.targetPath == "~/.cursor/mcp.json")
    #expect(
        snippet.text == """
            {
              "mcpServers": {
                "bison": {
                  "url": "http://127.0.0.1:43210/mcp",
                  "headers": {
                    "Authorization": "Bearer s3cr3t-TOKEN_abcdef"
                  }
                }
              }
            }

            """)
}

@Test("VS Code gets a percent-encoded vscode:mcp/install link and a `servers` snippet of type http", .spec("MCP-14"))
func vsCodeArtifacts() throws {
    let link = try artifact(.vsCode, .deeplink, makeSetup())
    #expect(
        link.text
            == "vscode:mcp/install?%7B%22name%22%3A%22bison%22%2C%22type%22%3A%22http%22%2C%22url%22%3A%22http%3A%2F%2F127.0.0.1%3A43210%2Fmcp%22%2C%22headers%22%3A%7B%22Authorization%22%3A%22Bearer%20s3cr3t-TOKEN_abcdef%22%7D%7D"
    )
    let snippet = try artifact(.vsCode, .fileSnippet, makeSetup())
    #expect(snippet.targetPath == "~/Library/Application Support/Code/User/mcp.json")
    #expect(
        snippet.text == """
            {
              "servers": {
                "bison": {
                  "type": "http",
                  "url": "http://127.0.0.1:43210/mcp",
                  "headers": {
                    "Authorization": "Bearer s3cr3t-TOKEN_abcdef"
                  }
                }
              }
            }

            """)
}

@Test("Codex gets a TOML table with http_headers and a 180 s tool timeout", .spec("MCP-14"), .spec("MCP-22"))
func codexSnippet() throws {
    let snippet = try artifact(.codex, .fileSnippet, makeSetup())
    #expect(snippet.targetPath == "~/.codex/config.toml")
    #expect(
        snippet.text == """
            [mcp_servers.bison]
            url = "http://127.0.0.1:43210/mcp"
            http_headers = { Authorization = "Bearer s3cr3t-TOKEN_abcdef" }
            tool_timeout_sec = 180

            """)
}

@Test("Windsurf and Zed snippets use their own keys and are marked post-MVP", .spec("MCP-14"))
func windsurfAndZed() throws {
    let setup = try makeSetup()
    let windsurf = try artifact(.windsurf, .fileSnippet, setup)
    #expect(windsurf.targetPath == "~/.codeium/windsurf/mcp_config.json")
    #expect(windsurf.text.contains(#""serverUrl": "http://127.0.0.1:43210/mcp""#))
    let zed = try artifact(.zed, .fileSnippet, setup)
    #expect(zed.targetPath == "~/.config/zed/settings.json")
    #expect(zed.text.hasPrefix("{\n  \"context_servers\": {\n    \"bison\": {\n      \"url\""))
    for guide in [setup.guide(for: .windsurf), setup.guide(for: .zed), setup.guide(for: .codex)] {
        #expect(!guide.isAvailableInMVP && guide.note == nil && !guide.artifacts[0].instructions.isEmpty)
    }
}

@Test("guides cover every client in order, MVP clients first-class", .spec("MCP-14"))
func guidesCoverEveryClient() throws {
    let guides = try makeSetup().guides
    #expect(guides.map(\.client) == MCPClient.allCases)
    #expect(guides.filter(\.isAvailableInMVP).map(\.client) == [.claudeCode, .claudeDesktop, .cursor, .vsCode])
    #expect(MCPClient.allCases.map(\.displayName).allSatisfy { !$0.isEmpty })
    #expect(MCPClient.vsCode.displayName == "VS Code" && MCPClient.codex.displayName == "Codex CLI")
    for guide in guides {
        for artifact in guide.artifacts where artifact.kind == .fileSnippet && guide.client != .codex {
            #expect(try JSONSerialization.jsonObject(with: Data(artifact.text.utf8)) is [String: Any])
        }
    }
}

// MARK: - Escaping

@Test("server names with spaces and quotes are escaped for shell, JSON, TOML and URLs", .spec("MCP-14"))
func awkwardServerNames() throws {
    let setup = try makeSetup(name: #"it's "my" db"#)
    #expect(try artifact(.claudeCode, .command, setup).text.contains(#" 'it'\''s "my" db' "#))
    #expect(try artifact(.cursor, .fileSnippet, setup).text.contains(#""it's \"my\" db": {"#))
    #expect(try artifact(.codex, .fileSnippet, setup).text.hasPrefix(#"[mcp_servers."it's \"my\" db"]"#))
    #expect(try artifact(.cursor, .deeplink, setup).text.contains("name=it%27s%20%22my%22%20db&"))
    #expect(try queryValue("name", in: artifact(.cursor, .deeplink, setup).text) == #"it's "my" db"#)
    let vsLink = try artifact(.vsCode, .deeplink, setup).text
    let json = try #require(vsLink.dropFirst("vscode:mcp/install?".count).removingPercentEncoding)
    let object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    #expect(object["name"] as? String == #"it's "my" db"# && object["type"] as? String == "http")

    let unicode = try makeSetup(name: "Бизон 🦬")
    #expect(try artifact(.codex, .fileSnippet, unicode).text.hasPrefix(#"[mcp_servers."Бизон 🦬"]"#))
    #expect(
        try artifact(.cursor, .deeplink, unicode).text.contains("name=%D0%91%D0%B8%D0%B7%D0%BE%D0%BD%20%F0%9F%A6%AC&"))
    #expect(try artifact(.claudeCode, .command, unicode).text.contains(" 'Бизон 🦬' "))
    #expect(try artifact(.codex, .fileSnippet, makeSetup(name: "my_db-2")).text.hasPrefix("[mcp_servers.my_db-2]"))
}

@Test("JSON strings escape quotes, backslashes and every control character")
func jsonEscaping() {
    #expect(TextEscaping.jsonString("a\"b\\c\n\r\t\u{08}\u{0C}\u{01}\u{1F}é/") == #""a\"b\\c\n\r\t\b\f\u0001\u001fé/""#)
    #expect(TextEscaping.jsonString("") == #""""#)
}

@Test("TOML strings and keys follow TOML 1.0, including DEL")
func tomlEscaping() {
    #expect(TextEscaping.tomlString("a\"b\\c\n\r\t\u{08}\u{0C}\u{01}\u{7F}é") == #""a\"b\\c\n\r\t\b\f\u0001\u007Fé""#)
    #expect(TextEscaping.tomlKey("bison") == "bison" && TextEscaping.tomlKey("a_b-9") == "a_b-9")
    #expect(TextEscaping.tomlKey("a.b") == #""a.b""# && TextEscaping.tomlKey("") == #""""#)
}

@Test("shell words are single-quoted unless plain, so $, backticks and = are inert")
func shellQuoting() {
    #expect(TextEscaping.shellWord("http://127.0.0.1:1/mcp") == "http://127.0.0.1:1/mcp")
    #expect(TextEscaping.shellWord("") == "''")
    #expect(TextEscaping.shellWord("a'b") == #"'a'\''b'"#)
    #expect(TextEscaping.shellWord("$(rm -rf ~)`x`") == "'$(rm -rf ~)`x`'")
    #expect(TextEscaping.shellWord("=cmd") == "'=cmd'" && TextEscaping.shellWord("a b") == "'a b'")
    #expect(TextEscaping.shellWord("http://h/?a=b&c") == "'http://h/?a=b&c'")
}

@Test("percent encoding keeps only RFC 3986 unreserved characters")
func percentEncoding() {
    #expect(TextEscaping.percentEncoded("aZ09-._~") == "aZ09-._~")
    #expect(TextEscaping.percentEncoded("a b+c/=&%é") == "a%20b%2Bc%2F%3D%26%25%C3%A9")
}

// MARK: - Validation and redaction

@Test("invalid URLs, tokens and names are refused", .spec("MCP-14"))
func validation() throws {
    for url in ["ftp://127.0.0.1/mcp", "http:///mcp", "http://u:p@127.0.0.1/mcp", "http://127.0.0.1/mcp#x", "mcp"] {
        #expect(throws: MCPClientSetupError.invalidServerURL) {
            try MCPClientSetup(serverURL: URL(string: url)!, token: token)
        }
    }
    #expect(throws: Never.self) { try MCPClientSetup(serverURL: URL(string: "https://[::1]:9/mcp")!, token: "a+/b==") }
    for bad in ["", "===", "a b", "abc\r\nX-Evil: 1", "abc=def", "tök", "a\"b"] {
        #expect(throws: MCPClientSetupError.invalidToken) { try makeSetup(token: bad) }
    }
    for bad in ["", "-rm", String(repeating: "a", count: 65), "a\nb"] {
        #expect(throws: MCPClientSetupError.invalidServerName) { try makeSetup(name: bad) }
    }
    for error in [MCPClientSetupError.invalidServerURL, .invalidToken, .invalidServerName] {
        #expect(!error.message.isEmpty && !error.recoverySuggestion.isEmpty)
    }
}

@Test("the redacted copy masks the token everywhere and descriptions never include it", .spec("MCP-14"))
func redaction() throws {
    let setup = try makeSetup()
    let redacted = setup.redacted
    #expect(redacted.isRedacted && !setup.isRedacted)
    #expect(redacted.authorizationHeader == "Bearer ••••••••cdef")
    for guide in redacted.guides {
        for artifact in guide.artifacts {
            let decoded = artifact.text.removingPercentEncoding ?? artifact.text
            #expect(!decoded.contains(token))
        }
    }
    #expect(try artifact(.claudeCode, .command, redacted).text.hasSuffix("'Authorization: Bearer ••••••••cdef'"))
    #expect(try makeSetup(token: "short").redacted.authorizationHeader == "Bearer ••••••••")
    #expect(!"\(setup)".contains(token) && !String(reflecting: setup).contains(token))
    #expect("\(setup)" == "MCPClientSetup(bison, http://127.0.0.1:43210/mcp)")
}

// MARK: - MCPConfigValue

@Test("config values compare semantically and convert from JSONSerialization output")
func configValues() throws {
    let a = MCPConfigValue.object([("x", .integer(1)), ("y", .array([.string("s")]))])
    let b = MCPConfigValue.object([("y", .array([.string("s")])), ("x", .integer(1))])
    #expect(a == b && a != .object([("x", .integer(1))]) && a != .string("x"))
    #expect(MCPConfigValue.array([.integer(1), .integer(2)]) != .array([.integer(2), .integer(1)]))
    #expect(a["x"] == .integer(1) && a["z"] == nil && MCPConfigValue.string("s")["x"] == nil)
    #expect(MCPConfigValue.array([]).prettyJSON() == "[]" && MCPConfigValue.object([]).prettyJSON() == "{}")
    #expect(MCPConfigValue.integer(7).prettyJSON() == "7" && a.compactJSON == #"{"x":1,"y":["s"]}"#)

    let parsed = try JSONSerialization.jsonObject(with: Data(#"{"y":["s"],"x":1}"#.utf8))
    #expect(MCPConfigValue(foundation: parsed) == a)
    for unsupported: Any in [true, 1.5, NSNull(), ["a": [false]], [NSNull()]] {
        #expect(MCPConfigValue(foundation: unsupported) == nil)
    }
}

extension Data {
    fileprivate var utf8String: String { String(decoding: self, as: UTF8.self) }
}
