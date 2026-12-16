import BisonDomain
import Foundation
import SuiteTestSupport
import Testing

private func entry(token: String = "a") -> MCPConfigValue {
    .object([
        ("url", .string("http://127.0.0.1:1/mcp")),
        ("headers", .object([("Authorization", .string("Bearer " + token))])),
    ])
}

private func merge(_ text: String, token: String = "a", container: String = "mcpServers") throws -> ClientConfigMerge {
    try ClientConfigMerger.merge(text, serverName: "bison", entry: entry(token: token), containerKey: container)
}

private func status(_ text: String, token: String = "a") throws -> ClientConfigStatus {
    try ClientConfigMerger.status(of: text, serverName: "bison", entry: entry(token: token))
}

private let bisonBlock2 = """
      "mcpServers": {
        "bison": {
          "url": "http://127.0.0.1:1/mcp",
          "headers": {
            "Authorization": "Bearer a"
          }
        }
      }
    """

@Test("an empty or whitespace-only file becomes a fresh config", .spec("MCP-14"))
func mergeIntoEmptyFile() throws {
    for text in ["", "  \n\t"] {
        let result = try merge(text)
        #expect(result.previousStatus == .notConfigured && result.needsWrite)
        #expect(result.text == "{\n" + bisonBlock2 + "\n}\n")
        #expect(try status(text) == .notConfigured)
    }
}

@Test("a root without mcpServers gains it after the last member, in the file's indentation", .spec("MCP-14"))
func mergeAddsContainer() throws {
    let result = try merge("{\n  \"theme\": \"dark\"\n}\n")
    #expect(result.text == "{\n  \"theme\": \"dark\",\n" + bisonBlock2 + "\n}\n")
    #expect(try status(result.text) == .configured)

    // An empty root object is replaced by a pretty one.
    #expect(try merge("{ }\n").text == "{\n" + bisonBlock2 + "\n}\n")
}

@Test("other servers and settings are kept byte for byte; 4-space and tab indents are followed", .spec("MCP-14"))
func mergeKeepsOtherServers() throws {
    let original = """
        {
            "globalShortcut": "Cmd+Space",
            "mcpServers": {
                "other": {
                    "command": "/usr/bin/other",
                    "args": ["--flag", 1, true, null, {"k": [ ]}]
                }
            }
        }

        """
    let result = try merge(original)
    #expect(
        result.text == """
            {
                "globalShortcut": "Cmd+Space",
                "mcpServers": {
                    "other": {
                        "command": "/usr/bin/other",
                        "args": ["--flag", 1, true, null, {"k": [ ]}]
                    },
                    "bison": {
                        "url": "http://127.0.0.1:1/mcp",
                        "headers": {
                            "Authorization": "Bearer a"
                        }
                    }
                }
            }

            """)
    #expect(result.previousStatus == .notConfigured)

    let tabbed = try merge("{\n\t\"a\": \"Бизон 🦬 \\\"q\\\"\"\n}")
    #expect(
        tabbed.text.hasPrefix(
            "{\n\t\"a\": \"Бизон 🦬 \\\"q\\\"\",\n\t\"mcpServers\": {\n\t\t\"bison\": {\n\t\t\t\"url\""))
    // Members at column 0 stay there; nesting falls back to two-space steps.
    #expect(try merge("{\n\"a\": 1\n}").text.contains(",\n\"mcpServers\": {\n  \"bison\""))
}

@Test("one-line configs get the new entry on its own lines and stay valid", .spec("MCP-14"))
func mergeIntoCompactConfig() throws {
    let result = try merge(#"{"a":1}"#)
    #expect(result.text == "{\"a\":1,\n" + bisonBlock2 + "\n}")
    let emptyServers = try merge(#"{"mcpServers": {}}"#)
    #expect(try status(emptyServers.text) == .configured)
    #expect(try JSONSerialization.jsonObject(with: Data(emptyServers.text.utf8)) is [String: Any])
    let otherServer = try merge(#"{"mcpServers": {"x": {}}}"#)
    #expect(
        otherServer.text
            == "{\"mcpServers\": {\"x\": {},\n  \"bison\": {\n    \"url\": \"http://127.0.0.1:1/mcp\",\n    \"headers\": {\n      \"Authorization\": \"Bearer a\"\n    }\n  }\n}}"
    )
}

@Test("an identical entry is reported configured and left alone, whatever its key order", .spec("MCP-14"))
func alreadyConfigured() throws {
    let text = """
        {"mcpServers": {"bison": {"headers": {"Authorization": "Bearer a"}, "url": "http://127.0.0.1:1/mcp"}}}
        """
    let result = try merge(text)
    #expect(result.previousStatus == .configured && !result.needsWrite && result.text == text)
    #expect(try status(text) == .configured)
}

@Test("an entry with another token is replaced in place and reported as needing an update", .spec("MCP-14"))
func differentToken() throws {
    let text = """
        {
          "mcpServers": {
            "bison": { "url": "http://127.0.0.1:1/mcp", "headers": { "Authorization": "Bearer old" } },
            "zzz": { "command": "z" }
          },
          "after": 1
        }
        """
    #expect(try status(text) == .needsUpdate)
    let result = try merge(text)
    #expect(result.previousStatus == .needsUpdate && result.needsWrite)
    #expect(
        result.text == """
            {
              "mcpServers": {
                "bison": {
                  "url": "http://127.0.0.1:1/mcp",
                  "headers": {
                    "Authorization": "Bearer a"
                  }
                },
                "zzz": { "command": "z" }
              },
              "after": 1
            }
            """)
    // An entry this model can't represent (a boolean) also needs an update.
    #expect(try status(#"{"mcpServers": {"bison": true}}"#) == .needsUpdate)
}

@Test("status is notConfigured without the container or the server", .spec("MCP-14"))
func statusWithoutEntry() throws {
    #expect(try status(#"{"a": 1}"#) == .notConfigured)
    #expect(try status(#"{"mcpServers": {"other": {}}}"#) == .notConfigured)
}

@Test("VS Code's `servers` container works the same way", .spec("MCP-14"))
func customContainerKey() throws {
    let result = try merge(#"{"servers": {}, "inputs": []}"#, container: "servers")
    let object = try #require(try JSONSerialization.jsonObject(with: Data(result.text.utf8)) as? [String: Any])
    #expect((object["servers"] as? [String: Any])?["bison"] != nil && object["inputs"] != nil)
}

@Test("merging Claude Desktop's generated entry round-trips to configured", .spec("MCP-14"))
func claudeDesktopRoundTrip() throws {
    let setup = try MCPClientSetup(serverURL: URL(string: "http://127.0.0.1:43210/mcp")!, token: "abc")
    let desktop = setup.serverEntry(for: .claudeDesktop)
    let merged = try ClientConfigMerger.merge(#"{"mcpServers": {}}"#, serverName: "bison", entry: desktop)
    #expect(try ClientConfigMerger.status(of: merged.text, serverName: "bison", entry: desktop) == .configured)
    let regenerated = try MCPClientSetup(serverURL: setup.serverURL, token: "xyz").serverEntry(for: .claudeDesktop)
    #expect(try ClientConfigMerger.status(of: merged.text, serverName: "bison", entry: regenerated) == .needsUpdate)
}

@Test(
    "malformed JSON, comments and trailing commas are refused with a readable error", .spec("MCP-14"),
    arguments: [
        "{", "not json", #"{"a":1,}"#, "// c\n{}", "{ // c\n \"a\": 1 }", #"{"a": 01}"#, #"{"a": [1 2]}"#,
        #"{"a" 1}"#, #"{"a": "x"#, #"{"a":"#, #"{"a": ,}"#, #"{"\q": 1}"#, #"{"a":1"#, #"{"a":[1"#,
        #"{"a":1 "b":2}"#, #"{"a": "\"#, #"{"a":1,"#, #"{} x"#, "[1,",
    ])
func malformed(_ text: String) {
    #expect(throws: ClientConfigMergeError.invalidJSON) { try merge(text) }
    #expect(throws: ClientConfigMergeError.invalidJSON) { try status(text) }
}

@Test("non-object roots, non-object containers and duplicate keys are refused", .spec("MCP-14"))
func structuralErrors() {
    #expect(throws: ClientConfigMergeError.rootNotObject) { try merge("[1]") }
    #expect(throws: ClientConfigMergeError.rootNotObject) { try merge(#""text""#) }
    #expect(throws: ClientConfigMergeError.containerNotObject(key: "mcpServers")) { try merge(#"{"mcpServers": []}"#) }
    #expect(throws: ClientConfigMergeError.containerNotObject(key: "mcpServers")) {
        try status(#"{"mcpServers": 3}"#)
    }
    #expect(throws: ClientConfigMergeError.duplicateKey("mcpServers")) {
        try merge(#"{"mcpServers": {}, "mcpServers": {}}"#)
    }
    #expect(throws: ClientConfigMergeError.duplicateKey("bison")) {
        try merge(#"{"mcpServers": {"bison": {}, "bison": {}}}"#)
    }
    let errors: [ClientConfigMergeError] = [
        .invalidJSON, .rootNotObject, .containerNotObject(key: "k"), .duplicateKey("k"),
    ]
    for error in errors {
        #expect(!error.message.isEmpty && !error.recoverySuggestion.isEmpty)
    }
    #expect(ClientConfigMergeError.duplicateKey("k").message.contains("k"))
}

@Test("an entry under the old name for the same server is renamed where it stands, not added twice", .spec("MCP-14"))
func legacyNameForTheSameServerIsRenamed() throws {
    let text = """
        {
          "mcpServers": {
            "aaa": { "command": "a" },
            "bison": { "url": "http://127.0.0.1:1/mcp", "headers": { "Authorization": "Bearer old" } },
            "zzz": { "command": "z" }
          }
        }
        """
    let result = try ClientConfigMerger.merge(text, serverName: "tallhorn", entry: entry(), replacing: ["bison"])
    #expect(result.previousStatus == .needsUpdate && result.needsWrite)
    #expect(
        result.text == """
            {
              "mcpServers": {
                "aaa": { "command": "a" },
                "tallhorn": {
                  "url": "http://127.0.0.1:1/mcp",
                  "headers": {
                    "Authorization": "Bearer a"
                  }
                },
                "zzz": { "command": "z" }
              }
            }
            """)
}

@Test("an entry under the old name for another server is kept, and the new entry is added", .spec("MCP-14"))
func legacyNameForAnotherServerIsKept() throws {
    let text = #"{"mcpServers": {"bison": {"command": "gnu-bison-mcp"}}}"#
    let result = try ClientConfigMerger.merge(text, serverName: "tallhorn", entry: entry(), replacing: ["bison"])
    #expect(result.previousStatus == .notConfigured)
    #expect(result.text.contains(#""bison": {"command": "gnu-bison-mcp"}"#) && result.text.contains(#""tallhorn""#))
    // Without legacy names nothing is renamed.
    let plain = try ClientConfigMerger.merge(
        #"{"mcpServers": {"bison": {"url": "http://127.0.0.1:1/mcp"}}}"#, serverName: "tallhorn", entry: entry())
    #expect(plain.previousStatus == .notConfigured && plain.text.contains(#""bison""#))
}
