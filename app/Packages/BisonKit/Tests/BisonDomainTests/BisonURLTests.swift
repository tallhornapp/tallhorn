import BisonDomain
import Foundation
import SuiteTestSupport
import Testing

private let id = UUID(uuidString: "6F1C2A3B-4D5E-4F60-8172-93A4B5C6D7E8")!
private let lower = "6f1c2a3b-4d5e-4f60-8172-93a4b5c6d7e8"

private func parse(_ string: String) throws(BisonURLError) -> BisonURL { try BisonURL(string: string) }

private func namespace(_ db: String = "shop", _ coll: String = "orders") throws -> BisonNamespace {
    try BisonNamespace(connectionID: id, database: db, collection: coll)
}

// MARK: - Parsing

@Test("open links select a connection, database and collection", .spec("MCP-15"))
func parseOpen() throws {
    #expect(
        try parse("tallhorn://open?connection=\(lower)&db=sales&coll=orders")
            == .open(BisonLocation(connectionID: id, database: "sales", collection: "orders")))
    #expect(try parse("tallhorn://open?connection=\(id.uuidString)") == .open(BisonLocation(connectionID: id)))
    #expect(
        try parse("BISON://OPEN/?connection=\(lower)&db=sales")
            == .open(BisonLocation(connectionID: id, database: "sales")))
    #expect(
        try BisonURL(url: URL(string: "tallhorn://open?connection=\(lower)&utm_source=agent")!)
            == .open(BisonLocation(connectionID: id)))
}

@Test("links from before the rename (bison://) still open, and are written back as tallhorn://", .spec("MCP-15"))
func legacySchemeStillParses() throws {
    let legacy = try parse("bison://open?connection=\(lower)&db=sales&coll=orders")
    #expect(try legacy == .open(BisonLocation(connectionID: id, database: "sales", collection: "orders")))
    #expect(legacy.absoluteString == "tallhorn://open?connection=\(lower)&db=sales&coll=orders")
    #expect(try parse("bison://tab/\(lower)") == .focusTab(id))
    #expect(throws: BisonURLError.unsupportedScheme) { try parse("bisonx://open?connection=\(lower)") }
}

@Test("query links become a prefill with every query bar field, never an executed query", .spec("MCP-15"))
func parseQuery() throws {
    let link =
        "tallhorn://query?connection=\(lower)&db=shop&coll=orders&filter=%7B%20status%3A%20%22A%22%20%7D"
        + "&projection=%7Bname%3A1%7D&sort=%7Bts%3A-1%7D&collation=%7Blocale%3A%22fr%22%7D&limit=20&skip=5"
    guard case .prefillQuery(let prefill) = try parse(link) else {
        Issue.record("expected a query prefill")
        return
    }
    #expect(prefill.namespace == (try namespace()))
    #expect(
        prefill.draft
            == QueryDraft(
                filter: #"{ status: "A" }"#, projection: "{name:1}", sort: "{ts:-1}", collation: #"{locale:"fr"}"#,
                limit: "20", skip: "5"))
    #expect(!prefill.mentionsServerSideJavaScript)

    guard case .prefillQuery(let bare) = try parse("tallhorn://query?connection=\(lower)&db=shop&coll=orders") else {
        Issue.record("expected a query prefill")
        return
    }
    #expect(bare.draft.isEmpty)
}

@Test("pipeline links become a pipeline prefill", .spec("MCP-15"))
func parsePipeline() throws {
    let link =
        "tallhorn://pipeline?connection=\(lower)&db=shop&coll=orders&pipeline=%5B%7B%22%24match%22%3A%7B%7D%7D%5D"
    #expect(try parse(link) == .prefillPipeline(PipelinePrefill(namespace: namespace(), pipeline: #"[{"$match":{}}]"#)))
}

@Test("tab links focus a tab by UUID", .spec("MCP-15"))
func parseTab() throws {
    #expect(try parse("tallhorn://tab/\(lower)") == .focusTab(id))
    #expect(try parse("tallhorn://tab/\(id.uuidString)?ignored=1") == .focusTab(id))
    #expect(throws: BisonURLError.invalidTabID) { try parse("tallhorn://tab/nope") }
    for bad in ["tallhorn://tab", "tallhorn://tab/", "tallhorn://tab/\(lower)/x"] {
        #expect(throws: BisonURLError.self) { try parse(bad) }
    }
    #expect(throws: BisonURLError.malformed) { try parse("tallhorn://tab/\(lower)/x") }
}

@Test("`+` decodes as a space, %2B as a plus, and UTF-8 sequences as unicode", .spec("MCP-15"))
func percentDecoding() throws {
    let link =
        "tallhorn://query?connection=\(lower)&db=%D0%B1%D0%B0%D0%B7%D0%B0&coll=%F0%9F%A6%AC&filter=%7Ba%3A+1%2B2%7D"
    guard case .prefillQuery(let prefill) = try parse(link) else {
        Issue.record("expected a query prefill")
        return
    }
    #expect(prefill.namespace.database == "база" && prefill.namespace.collection == "🦬")
    #expect(prefill.draft.filter == "{a: 1+2}")
}

// MARK: - Building

@Test("links are built canonically and parse back to the same value", .spec("MCP-15"))
func roundTrips() throws {
    let tricky = "{ name: \"a+b & c=d %20 #x ?y /z\", note: \"Бизон 🦬\",\n\tn: 1 }"
    let links: [BisonURL] = [
        .open(try BisonLocation(connectionID: id)),
        .open(try BisonLocation(connectionID: id, database: "sales")),
        .open(try BisonLocation(connectionID: id, database: "sales-2026", collection: "my orders+2")),
        .prefillQuery(
            try QueryPrefill(namespace: namespace("база", "🦬"), draft: QueryDraft(filter: tricky, limit: "10"))),
        .prefillQuery(try QueryPrefill(namespace: namespace(), draft: QueryDraft())),
        .prefillPipeline(try PipelinePrefill(namespace: namespace(), pipeline: tricky)),
        .focusTab(id),
    ]
    for link in links {
        #expect(try BisonURL(url: link.url) == link)
        #expect(try parse(link.absoluteString) == link)
    }
    #expect(
        BisonURL.open(try BisonLocation(connectionID: id, database: "sales", collection: "orders")).absoluteString
            == "tallhorn://open?connection=\(lower)&db=sales&coll=orders")
    #expect(BisonURL.focusTab(id).absoluteString == "tallhorn://tab/\(lower)")
    #expect(
        BisonURL.prefillQuery(
            try QueryPrefill(namespace: namespace(), draft: QueryDraft(filter: "{a: 1+2}", sort: "{b:1}"))
        )
        .absoluteString
            == "tallhorn://query?connection=\(lower)&db=shop&coll=orders&filter=%7Ba%3A%201%2B2%7D&sort=%7Bb%3A1%7D")
    #expect(
        BisonURL.prefillPipeline(try PipelinePrefill(namespace: namespace(), pipeline: "[]")).absoluteString
            == "tallhorn://pipeline?connection=\(lower)&db=shop&coll=orders&pipeline=%5B%5D")
}

// MARK: - Rejections

@Test("other schemes and unknown actions are refused", .spec("MCP-15"))
func wrongSchemeOrHost() {
    for link in ["https://open?connection=\(lower)", "javascript:alert(1)", "file:///etc/passwd", "bison-evil://open"] {
        #expect(throws: BisonURLError.unsupportedScheme) { try parse(link) }
    }
    for link in ["tallhorn://evil?connection=\(lower)", "tallhorn://execute?connection=\(lower)&db=a&coll=b"] {
        #expect(throws: BisonURLError.unknownAction) { try parse(link) }
    }
}

@Test("malformed links are refused", .spec("MCP-15"))
func malformedLinks() {
    let links = [
        "tallhorn://open?connection=\(lower)&db=%ZZ", "tallhorn://open?connection=\(lower)&db=%C3%28",
        "tallhorn://open?connection=\(lower)&db", "tallhorn://open:80?connection=\(lower)",
        "tallhorn://u@open?connection=\(lower)",
        "tallhorn://open?connection=\(lower)#frag", "tallhorn://open/extra?connection=\(lower)",
        "tallhorn:open?connection=\(lower)",
        "tallhorn://open?connection=\(lower)&filter=100%",
        "tallhorn://open?connection=\(lower)&db=a b", "tallhorn://open?connection=\(lower)&db=база",
        "tallhorn://open?connection=\(lower)&db=a%2", "tallhorn://open?connection=\(lower)&db=\"x\"",
        "tallhorn://open?connection=\(lower)&x=" + String(repeating: "a", count: BisonURL.maxURLLength),
    ]
    for link in links {
        #expect(throws: BisonURLError.malformed) { try parse(link) }
    }
}

@Test("missing, repeated and invalid parameters are refused", .spec("MCP-15"))
func invalidParameters() {
    let base = "tallhorn://query?connection=\(lower)&db=shop&coll=orders"
    let cases: [(String, BisonURLError)] = [
        ("tallhorn://open", .missingParameter("connection")),
        ("tallhorn://open?db=shop", .missingParameter("connection")),
        ("tallhorn://open?connection=\(lower)&coll=orders", .missingParameter("db")),
        ("tallhorn://query?connection=\(lower)&coll=orders", .missingParameter("db")),
        ("tallhorn://query?connection=\(lower)&db=shop", .missingParameter("coll")),
        ("tallhorn://pipeline?connection=\(lower)&db=shop&coll=orders", .missingParameter("pipeline")),
        ("tallhorn://pipeline?connection=\(lower)&db=shop&coll=orders&pipeline=", .missingParameter("pipeline")),
        ("tallhorn://open?connection=not-a-uuid", .invalidConnectionID),
        ("tallhorn://open?connection=", .invalidConnectionID),
        ("tallhorn://open?connection=\(lower)&connection=\(lower)", .duplicateParameter("connection")),
        ("\(base)&filter=%7B%7D&filter=%7B%7D", .duplicateParameter("filter")),
        ("tallhorn://open?connection=\(lower)&db=", .invalidName("db")),
        ("tallhorn://open?connection=\(lower)&db=a.b", .invalidName("db")),
        ("tallhorn://open?connection=\(lower)&db=a%24b", .invalidName("db")),
        ("tallhorn://open?connection=\(lower)&db=a%2Fb", .invalidName("db")),
        ("tallhorn://open?connection=\(lower)&db=a%0Ab", .invalidName("db")),
        ("tallhorn://open?connection=\(lower)&db=" + String(repeating: "d", count: 64), .invalidName("db")),
        ("tallhorn://open?connection=\(lower)&db=a&coll=%24cmd", .invalidName("coll")),
        ("tallhorn://open?connection=\(lower)&db=a&coll=.hidden", .invalidName("coll")),
        ("tallhorn://open?connection=\(lower)&db=a&coll=a%00b", .invalidName("coll")),
        ("tallhorn://open?connection=\(lower)&db=a&coll=", .invalidName("coll")),
        ("\(base)&limit=abc", .invalidNumber("limit")),
        ("\(base)&limit=-1", .invalidNumber("limit")),
        ("\(base)&skip=12345678901", .invalidNumber("skip")),
        ("\(base)&limit=%D9%A3", .invalidNumber("limit")),  // Arabic-Indic digit three
        ("\(base)&filter=%7B%00%7D", .invalidText("filter")),
        ("\(base)&sort=%E2%80%AE%7B%7D", .invalidText("sort")),  // right-to-left override
        ("\(base)&projection=%E2%81%A6x", .invalidText("projection")),  // left-to-right isolate
        (
            "\(base)&filter=" + String(repeating: "a", count: BisonURL.maxTextBytes + 1),
            .textTooLong("filter", limit: 16_384)
        ),
        (
            "tallhorn://pipeline?connection=\(lower)&db=shop&coll=orders&pipeline="
                + String(repeating: "%C3%A9", count: BisonURL.maxTextBytes / 2 + 1),
            .textTooLong("pipeline", limit: 16_384)
        ),
    ]
    for (link, error) in cases {
        #expect(throws: error, "\(link.prefix(120))") { try parse(link) }
    }
}

@Test("text at the size limit, newlines and tabs are accepted", .spec("MCP-15"))
func acceptedEdges() throws {
    let base = "tallhorn://query?connection=\(lower)&db=shop&coll=orders"
    let atLimit = String(repeating: "a", count: BisonURL.maxTextBytes)
    guard case .prefillQuery(let prefill) = try parse("\(base)&filter=\(atLimit)&sort=%7B%0A%09a%3A1%0D%0A%7D&limit=0")
    else {
        Issue.record("expected a query prefill")
        return
    }
    #expect(prefill.draft.filter.utf8.count == BisonURL.maxTextBytes && prefill.draft.sort == "{\n\ta:1\r\n}")
    #expect(prefill.draft.limit == "0")
    let longest = String(repeating: "c", count: 255)
    #expect(throws: Never.self) {
        try BisonLocation(connectionID: id, database: String(repeating: "d", count: 63), collection: longest)
    }
}

@Test("injection attempts stay inert text, and server-side JavaScript is flagged for the confirmation", .spec("MCP-15"))
func injectionAttempts() throws {
    // A javascript: value is just a (valid) database name; nothing interprets it.
    #expect(
        try parse("tallhorn://open?connection=\(lower)&db=javascript%3Aalert(1)")
            == .open(BisonLocation(connectionID: id, database: "javascript:alert(1)")))
    // A nested bison:// link in a parameter is data too.
    let nested =
        "tallhorn://query?connection=\(lower)&db=shop&coll=orders&filter="
        + TextEscaping.percentEncoded("tallhorn://query?connection=\(lower)&db=admin&coll=x")
    guard case .prefillQuery(let outer) = try parse(nested) else {
        Issue.record("expected a query prefill")
        return
    }
    #expect(outer.namespace.database == "shop" && outer.draft.filter.hasPrefix("tallhorn://"))

    let whereFilter =
        "tallhorn://query?connection=\(lower)&db=shop&coll=orders&filter="
        + TextEscaping.percentEncoded(#"{ $where: "while(true){}" }"#)
    guard case .prefillQuery(let query) = try parse(whereFilter) else {
        Issue.record("expected a query prefill")
        return
    }
    #expect(query.mentionsServerSideJavaScript)
    let pipeline = try PipelinePrefill(namespace: namespace(), pipeline: #"[{"$group": {"_id": {"$function": {}}}}]"#)
    #expect(pipeline.mentionsServerSideJavaScript)
    #expect(!(try PipelinePrefill(namespace: namespace(), pipeline: "[]")).mentionsServerSideJavaScript)
    #expect(throws: BisonURLError.invalidName("coll")) {
        try BisonNamespace(connectionID: id, database: "a", collection: "$where")
    }
}

@Test("errors have messages that never echo the link's values", .spec("MCP-15"))
func errorMessages() {
    let errors: [BisonURLError] = [
        .unsupportedScheme, .unknownAction, .malformed, .missingParameter("db"), .duplicateParameter("db"),
        .invalidConnectionID, .invalidTabID, .invalidName("db"), .invalidNumber("limit"), .invalidText("filter"),
        .textTooLong("filter", limit: 16_384),
    ]
    for error in errors {
        #expect(!error.message.isEmpty && !error.recoverySuggestion.isEmpty)
    }
    #expect(BisonURLError.textTooLong("filter", limit: 16_384).message.contains("16"))
    #expect(BisonURLError.missingParameter("coll").message.contains("coll"))
}

@Test("server-side JavaScript is noticed however the $ is written", .spec("MCP-15"))
func escapedJavaScriptOperators() {
    for text in [#"{"$where": "1"}"#, #"{"$where": "1"}"#, #"{ "\x24function": {} }"#, #"{ $WHERE: 1 }"#] {
        #expect(BisonURL.mentionsServerSideJavaScript(text), "\(text)")
    }
    #expect(!BisonURL.mentionsServerSideJavaScript(#"{ where: 1, function: 2 }"#))
}

@Test("the warning parses the text, so a key escaped in the link is caught by what it means", .spec("MCP-15", "MCP-30"))
func parsedJavaScriptOperators() throws {
    // In a quoted key `\h` is just `h` and `\x66` is `f`: these are `$where` and `$function`, which the text check
    // alone misses.
    for filter in [
        #"{ "$w\here": "sleep(5000) || true" }"#, #"{ $expr: { "$\x66unction": { body: "", args: [], lang: "js" } } }"#,
    ] {
        #expect(!BisonURL.mentionsServerSideJavaScript(filter), "the text check alone misses \(filter)")
        let prefill = try QueryPrefill(namespace: namespace(), draft: QueryDraft(filter: filter))
        #expect(prefill.mentionsServerSideJavaScript, "\(filter)")
    }
    let projection = try QueryPrefill(
        namespace: namespace(), draft: QueryDraft(projection: #"{ x: { "$accumulator": {} } }"#))
    #expect(projection.mentionsServerSideJavaScript)
    // A value that only mentions an operator is just text, once the query parses.
    let quoted = try QueryPrefill(namespace: namespace(), draft: QueryDraft(filter: #"{ note: "$where" }"#))
    #expect(!quoted.mentionsServerSideJavaScript)
    // Text that doesn't parse falls back to the text check.
    let broken = try QueryPrefill(namespace: namespace(), draft: QueryDraft(filter: #"{ $where: "#))
    #expect(broken.mentionsServerSideJavaScript)
}

@Test("pipeline links are parsed too, commented-out stages included", .spec("MCP-15", "MCP-30"))
func parsedPipelineJavaScript() throws {
    let escaped = try PipelinePrefill(
        namespace: namespace(), pipeline: #"[{ $match: { "$w\here": "1" } }]"#)
    #expect(escaped.mentionsServerSideJavaScript)
    let disabled = try PipelinePrefill(
        namespace: namespace(), pipeline: "[\n  { $match: { a: 1 } },\n  // { $match: { \"$w\\here\": \"1\" } }\n]")
    #expect(disabled.mentionsServerSideJavaScript)
    let quoted = try PipelinePrefill(namespace: namespace(), pipeline: #"[{ $match: { note: "$function" } }]"#)
    #expect(!quoted.mentionsServerSideJavaScript)
    let stageError = try PipelinePrefill(namespace: namespace(), pipeline: #"[{ $match: 1, $where: "1" }]"#)
    #expect(stageError.mentionsServerSideJavaScript)
}

@Test("invisible format characters are refused in link text; emoji joiners are fine", .spec("MCP-15"))
func invisibleCharactersRefused() throws {
    let id = UUID().uuidString
    for scalar in ["\u{200B}", "\u{200E}", "\u{061C}", "\u{FEFF}", "\u{2066}"] {
        let filter = "{a:1}\(scalar)".addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        #expect(throws: BisonURLError.self, "\(scalar.unicodeScalars.first?.value ?? 0)") {
            _ = try BisonURL(string: "tallhorn://query?connection=\(id)&db=d&coll=c&filter=\(filter)")
        }
    }
    let emoji = "{name:\"👩‍💻\"}".addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
    _ = try BisonURL(string: "tallhorn://query?connection=\(id)&db=d&coll=c&filter=\(emoji)")
}
