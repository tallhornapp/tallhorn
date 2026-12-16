import Foundation
import MCPStdioRelay

// `bison-mcp`: launched by MCP clients over stdio. All logic lives in MCPStdioRelay (unit tested).
StdioRelay(appName: "Tallhorn").run(input: .standardInput, output: .standardOutput)
