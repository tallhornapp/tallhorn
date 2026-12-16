import Foundation

/// An MCP client the "Connect a client…" sheet knows how to set up (MCP-14).
public enum MCPClient: String, CaseIterable, Sendable, Hashable {
    case claudeCode, claudeDesktop, cursor, vsCode, codex, windsurf, zed

    /// Product names are proper nouns and are not localized.
    public var displayName: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .claudeDesktop: "Claude Desktop"
        case .cursor: "Cursor"
        case .vsCode: "VS Code"
        case .codex: "Codex CLI"
        case .windsurf: "Windsurf"
        case .zed: "Zed"
        }
    }

    /// The JSON key that holds servers in the client's config file; nil when it isn't set up through a JSON file
    /// (Claude Code uses a command; Codex uses TOML).
    public var configContainerKey: String? {
        switch self {
        case .claudeDesktop, .cursor, .windsurf: "mcpServers"
        case .vsCode: "servers"
        case .zed: "context_servers"
        case .claudeCode, .codex: nil
        }
    }

    /// SPEC MCP-14 tags Claude Code, Cursor, VS Code and Claude Desktop as MVP and the rest as v1.0.
    public var isAvailableInMVP: Bool {
        switch self {
        case .claudeCode, .claudeDesktop, .cursor, .vsCode: true
        case .codex, .windsurf, .zed: false
        }
    }
}

/// One way to set up a client: a command to run, a link to open, or a snippet to paste into a file.
public struct MCPSetupArtifact: Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable { case command, deeplink, fileSnippet }

    public var kind: Kind
    /// The exact text to copy, run or open.
    public var text: String
    /// Where a snippet goes (`~`-relative), or nil when there is no file.
    public var targetPath: String?
    /// One or two sentences telling the user what to do with `text`.
    public var instructions: String

    public init(kind: Kind, text: String, targetPath: String? = nil, instructions: String) {
        self.kind = kind
        self.text = text
        self.targetPath = targetPath
        self.instructions = instructions
    }
}

/// Everything the sheet shows for one client, best option first.
public struct MCPClientSetupGuide: Hashable, Sendable {
    public var client: MCPClient
    public var artifacts: [MCPSetupArtifact]
    /// A caveat worth showing next to the artifacts (prerequisites, known limits), if any.
    public var note: String?

    public var isAvailableInMVP: Bool { client.isAvailableInMVP }
}

/// Why client setup can't be generated.
public enum MCPClientSetupError: Error, Hashable, Sendable {
    case invalidServerURL
    case invalidToken
    case invalidServerName

    public var message: String {
        switch self {
        case .invalidServerURL:
            String(
                localized: "mcpClientSetup.theAgentServerAddress",
                defaultValue: "The agent server address isn't a valid http:// URL.")
        case .invalidToken:
            String(
                localized: "mcpClientSetup.theAgentAccessToken",
                defaultValue: "The agent access token contains characters a client can't send.")
        case .invalidServerName:
            String(
                localized: "mcpClientSetup.theServerNameMust",
                defaultValue: "The server name must be 1–64 characters with no control characters.")
        }
    }

    public var recoverySuggestion: String {
        switch self {
        case .invalidServerURL:
            String(
                localized: "mcpClientSetup.checkThePortIn",
                defaultValue: "Check the port in Settings ▸ Agents, then try again.")
        case .invalidToken:
            String(
                localized: "mcpClientSetup.regenerateTheTokenIn",
                defaultValue: "Regenerate the token in Settings ▸ Agents.")
        case .invalidServerName:
            String(localized: "mcpClientSetup.useAShortName", defaultValue: "Use a short name such as “tallhorn”.")
        }
    }
}

/// Builds per-client setup artifacts for Bison's localhost HTTP MCP server (MCP-13, MCP-14, ADR 0016).
///
/// Every format below passes the bearer token as an `Authorization` header. Client config formats are the ones
/// documented by each vendor as of 2026-09; assumptions that spike S3 still has to confirm are marked `[?]`.
public struct MCPClientSetup: Hashable, Sendable {
    public let serverURL: URL
    public let serverName: String
    /// True for the display copy made by `redacted`; its artifacts can't be used to connect.
    public let isRedacted: Bool
    private let token: String

    /// What `redacted` shows in place of the token: a fixed-width mask (so the length isn't revealed) plus the last
    /// four characters, enough to tell two tokens apart.
    public static let tokenMask = "••••••••"

    /// Codex's default tool timeout is 60 s; long queries need longer (MCP-22).
    public static let codexToolTimeoutSeconds = 180

    /// Names the server had in clients' configs before the app was renamed (Bison, 1.x); re-adding it replaces them.
    public static let legacyServerNames = ["bison"]

    public init(serverURL: URL, token: String, serverName: String = "tallhorn") throws(MCPClientSetupError) {
        guard let scheme = serverURL.scheme?.lowercased(), scheme == "http" || scheme == "https",
            let host = serverURL.host(), !host.isEmpty, serverURL.user() == nil, serverURL.password() == nil,
            serverURL.fragment() == nil
        else { throw .invalidServerURL }
        // RFC 6750 b64token. Anything else could smuggle a CR/LF into a header or break out of a config string.
        let tokenCharacters = "-._~+/".unicodeScalars
        var body = Substring(token)
        while body.last == "=" { body.removeLast() }
        guard !body.isEmpty,
            body.unicodeScalars.allSatisfy({ TextEscaping.isASCIIAlphanumeric($0) || tokenCharacters.contains($0) })
        else { throw .invalidToken }
        guard (1...64).contains(serverName.count), !serverName.hasPrefix("-"),
            !serverName.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { throw .invalidServerName }
        self.init(serverURL: serverURL, serverName: serverName, token: token, isRedacted: false)
    }

    private init(serverURL: URL, serverName: String, token: String, isRedacted: Bool) {
        self.serverURL = serverURL
        self.serverName = serverName
        self.token = token
        self.isRedacted = isRedacted
    }

    /// A copy whose artifacts show a masked token, for display and screenshots. Copy buttons use the original.
    public var redacted: MCPClientSetup {
        let masked = token.count >= 16 ? Self.tokenMask + token.suffix(4) : Self.tokenMask
        return MCPClientSetup(serverURL: serverURL, serverName: serverName, token: masked, isRedacted: true)
    }

    /// The `Authorization` header value clients send.
    public var authorizationHeader: String { "Bearer " + token }

    /// Guides for every client, in the sheet's order.
    public var guides: [MCPClientSetupGuide] { MCPClient.allCases.map(guide(for:)) }

    public func guide(for client: MCPClient) -> MCPClientSetupGuide {
        switch client {
        case .claudeCode: claudeCodeGuide
        case .claudeDesktop: claudeDesktopGuide
        case .cursor: cursorGuide
        case .vsCode: vsCodeGuide
        case .codex: codexGuide
        case .windsurf: windsurfGuide
        case .zed: zedGuide
        }
    }

    /// The server entry a client stores under its servers key; `ClientConfigMerger` writes and compares these.
    public func serverEntry(for client: MCPClient) -> MCPConfigValue {
        switch client {
        case .claudeDesktop:
            // claude_desktop_config.json only launches stdio servers, and a Custom Connector is reached from
            // Anthropic's cloud, which can't see 127.0.0.1 and can't send a static bearer header. The supported
            // bridge is the `mcp-remote` stdio proxy. The header goes through an env var because mcp-remote's docs
            // recommend it (arguments with spaces are mangled on some platforms). `--allow-http` is needed for a
            // plain-http URL [?: newer mcp-remote versions exempt localhost; the flag is harmless either way].
            .object([
                ("command", .string("npx")),
                (
                    "args",
                    .array([
                        .string("-y"), .string("mcp-remote"), .string(serverURL.absoluteString), .string("--header"),
                        .string("Authorization:${TALLHORN_MCP_AUTHORIZATION}"), .string("--allow-http"),
                    ])
                ),
                ("env", .object([("TALLHORN_MCP_AUTHORIZATION", .string(authorizationHeader))])),
            ])
        case .vsCode:
            .object(vsCodeMembers)
        case .windsurf:
            // Windsurf names the remote URL `serverUrl` [?: it also accepts `url` in recent builds].
            .object([("serverUrl", .string(serverURL.absoluteString)), ("headers", headers)])
        case .claudeCode, .cursor, .codex, .zed:
            .object([("url", .string(serverURL.absoluteString)), ("headers", headers)])
        }
    }

    // MARK: - Clients

    private var headers: MCPConfigValue { .object([("Authorization", .string(authorizationHeader))]) }

    private var vsCodeMembers: [(key: String, value: MCPConfigValue)] {
        [("type", .string("http")), ("url", .string(serverURL.absoluteString)), ("headers", headers)]
    }

    private func document(_ containerKey: String, _ client: MCPClient) -> String {
        MCPConfigValue.object([(containerKey, .object([(serverName, serverEntry(for: client))]))]).prettyJSON() + "\n"
    }

    /// `claude mcp add --transport http` (Claude Code ≥ 1.0). User scope, so it works in every project.
    private var claudeCodeGuide: MCPClientSetupGuide {
        let words = [
            "claude", "mcp", "add", "--transport", "http", "--scope", "user", serverName, serverURL.absoluteString,
            "--header", "Authorization: " + authorizationHeader,
        ]
        let command = MCPSetupArtifact(
            kind: .command, text: words.map(TextEscaping.shellWord).joined(separator: " "),
            instructions: String(
                localized: "mcpClientSetup.runThisInTerminal",
                defaultValue: "Run this in Terminal. It adds Tallhorn to Claude Code for all your projects.")
        )
        return MCPClientSetupGuide(client: .claudeCode, artifacts: [command])
    }

    private var claudeDesktopGuide: MCPClientSetupGuide {
        let snippet = MCPSetupArtifact(
            kind: .fileSnippet, text: document("mcpServers", .claudeDesktop),
            targetPath: "~/Library/Application Support/Claude/claude_desktop_config.json",
            instructions: String(
                localized:
                    "mcpClientSetup.bisonCanAddThis",
                defaultValue:
                    "Tallhorn can add this entry to Claude Desktop's config for you. Restart Claude Desktop afterwards."
            ))
        return MCPClientSetupGuide(
            client: .claudeDesktop, artifacts: [snippet],
            note: String(
                localized: "mcpClientSetup.claudeDesktopOnlyStarts",
                defaultValue: """
                    Claude Desktop only starts local command servers, so Tallhorn connects through the “mcp-remote” \
                    bridge, which needs Node.js (npx). Custom Connectors can't reach servers on this Mac.
                    """))
    }

    /// Cursor's install deeplink carries the server entry as base64 JSON. The base64 is percent-encoded because a
    /// raw `+` in a query decodes as a space [?: Cursor's docs show it unencoded; both decode the same].
    private var cursorGuide: MCPClientSetupGuide {
        let config = Data(serverEntry(for: .cursor).compactJSON.utf8).base64EncodedString()
        let link = MCPSetupArtifact(
            kind: .deeplink,
            text: "cursor://anysphere.cursor-deeplink/mcp/install?name=" + TextEscaping.percentEncoded(serverName)
                + "&config=" + TextEscaping.percentEncoded(config),
            instructions: String(
                localized: "mcpClientSetup.opensCursorWhichAsks",
                defaultValue: "Opens Cursor, which asks you to confirm adding the Tallhorn server."))
        let snippet = MCPSetupArtifact(
            kind: .fileSnippet, text: document("mcpServers", .cursor), targetPath: "~/.cursor/mcp.json",
            instructions: String(
                localized: "mcpClientSetup.orAddTheEntry",
                defaultValue: "Or add the entry to “mcpServers” in Cursor's global MCP config."))
        return MCPClientSetupGuide(client: .cursor, artifacts: [link, snippet])
    }

    /// VS Code's `vscode:mcp/install?<encoded JSON>` takes the server entry plus its `name`; config files use
    /// "servers", not "mcpServers".
    private var vsCodeGuide: MCPClientSetupGuide {
        let install = MCPConfigValue.object([("name", .string(serverName))] + vsCodeMembers)
        let link = MCPSetupArtifact(
            kind: .deeplink, text: "vscode:mcp/install?" + TextEscaping.percentEncoded(install.compactJSON),
            instructions: String(
                localized: "mcpClientSetup.opensVsCodeWhich",
                defaultValue: "Opens VS Code, which asks you to confirm installing the Tallhorn server."))
        let snippet = MCPSetupArtifact(
            kind: .fileSnippet, text: document("servers", .vsCode),
            targetPath: "~/Library/Application Support/Code/User/mcp.json",
            instructions: String(
                localized:
                    "mcpClientSetup.orRunMcpOpen",
                defaultValue:
                    "Or run “MCP: Open User Configuration” and add the entry to “servers”. A workspace's .vscode/mcp.json works too."
            ))
        return MCPClientSetupGuide(client: .vsCode, artifacts: [link, snippet])
    }

    /// Codex streamable-HTTP servers take `url` plus static `http_headers` [?: older builds also needed
    /// `experimental_use_rmcp_client = true`].
    private var codexGuide: MCPClientSetupGuide {
        let text = """
            [mcp_servers.\(TextEscaping.tomlKey(serverName))]
            url = \(TextEscaping.tomlString(serverURL.absoluteString))
            http_headers = { Authorization = \(TextEscaping.tomlString(authorizationHeader)) }
            tool_timeout_sec = \(Self.codexToolTimeoutSeconds)

            """
        let snippet = MCPSetupArtifact(
            kind: .fileSnippet, text: text, targetPath: "~/.codex/config.toml",
            instructions: String(
                localized: "mcpClientSetup.addThisTableTo",
                defaultValue: "Add this table to Codex's config file, then restart Codex."))
        return MCPClientSetupGuide(client: .codex, artifacts: [snippet])
    }

    private var windsurfGuide: MCPClientSetupGuide {
        let snippet = MCPSetupArtifact(
            kind: .fileSnippet, text: document("mcpServers", .windsurf),
            targetPath: "~/.codeium/windsurf/mcp_config.json",
            instructions: String(
                localized: "mcpClientSetup.addTheEntryTo",
                defaultValue: "Add the entry to “mcpServers” in Windsurf's MCP config, then refresh."))
        return MCPClientSetupGuide(client: .windsurf, artifacts: [snippet])
    }

    /// Zed calls MCP servers "context servers"; remote ones take `url` and `headers` [?: confirm in spike S3].
    private var zedGuide: MCPClientSetupGuide {
        let snippet = MCPSetupArtifact(
            kind: .fileSnippet, text: document("context_servers", .zed), targetPath: "~/.config/zed/settings.json",
            instructions: String(
                localized: "mcpClientSetup.addTheEntryToContext",
                defaultValue: "Add the entry to “context_servers” in Zed's settings."))
        return MCPClientSetupGuide(client: .zed, artifacts: [snippet])
    }
}

extension MCPClientSetup: CustomStringConvertible, CustomDebugStringConvertible {
    /// Never includes the token, so string interpolation into logs is safe.
    public var description: String { "MCPClientSetup(\(serverName), \(serverURL.absoluteString))" }
    public var debugDescription: String { description }
}
