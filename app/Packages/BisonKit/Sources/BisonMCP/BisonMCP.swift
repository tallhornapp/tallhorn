// BisonMCP: Bison's MCP tools, policy and wiring on top of SuiteKit's generic MCP framework
// (MCPCore, MCPPolicy, MCPAudit). See docs/SPEC.md §6 and docs/ARCHITECTURE.md §8.
//
// The app implements `ConnectionDirectory` (saved connections, clients, agent settings) and
// `AppController` (windows and tabs), then builds the server with `BisonMCPServerFactory`.

/// Namespace for BisonMCP-wide constants.
public enum BisonMCP {
    /// `_meta["anthropic/maxResultSizeChars"]` on data tools, so Claude Code keeps results inline.
    public static let maxResultSizeChars: Int64 = 200_000
    /// The custom URL scheme used for fallback links in app-control results (MCP-15, MCP-38).
    public static let urlScheme = "tallhorn"
}
