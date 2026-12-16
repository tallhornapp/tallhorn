import Foundation
import Testing

@testable import StringsCore

private func directory(_ files: [String: String]) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "strings-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    for (name, text) in files { try Data(text.utf8).write(to: url.appending(path: name)) }
    return url
}

@Test("nested JSON flattens to dotted keys and directories merge")
func loadsAndMerges() throws {
    let app = try directory([
        "en.json": #"{"overview": {"title": "%lld collections", "refresh": "Refresh"}}"#,
        "fr.json": #"{"overview": {"title": "%lld collections"}}"#,
    ])
    let suite = try directory(["en.json": #"{"suite": {"problem": {"retry": "Try Again"}}}"#])
    let localizations = try Localizations.load(from: [app, suite])
    #expect(
        localizations.source == [
            "overview.title": "%lld collections", "overview.refresh": "Refresh", "suite.problem.retry": "Try Again",
        ])
    #expect(localizations.drift(of: "fr").missing == ["overview.refresh", "suite.problem.retry"])
    #expect(localizations.drift(of: "fr").stale.isEmpty)
}

@Test("a key defined twice, bad JSON, a non-string value or no English stops generation")
func loadErrors() throws {
    let a = try directory(["en.json": #"{"x": {"y": "1"}}"#])
    let b = try directory(["en.json": #"{"x": {"y": "2"}}"#])
    #expect(throws: StringsError.self) { try Localizations.load(from: [a, b]) }
    #expect(throws: StringsError.self) { try Localizations.load(from: [directory(["en.json": "{"])]) }
    #expect(throws: StringsError.self) { try Localizations.load(from: [directory(["en.json": #"{"x": 1}"#])]) }
    #expect(throws: StringsError.self) { try Localizations.load(from: [directory(["en.json": "[]"])]) }
    #expect(throws: StringsError.self) { try Localizations.load(from: [directory(["fr.json": "{}"])]) }
}

@Test("placeholders compare by type in argument order; positional ones may move")
func placeholders() {
    #expect(Placeholders.types(in: "%lld of %@") == ["lld", "@"])
    #expect(Placeholders.types(in: "%2$@ — %1$lld") == ["lld", "@"])
    #expect(Placeholders.types(in: "100%% done") == [])
    #expect(Placeholders.skeleton("%lld%% of %@") == "\u{FFFC}% of \u{FFFC}")

    let localizations = Localizations(strings: [
        "en": ["a": "%lld rows", "b": "%@ and %lld"],
        "de": ["a": "%@ Zeilen", "b": "%2$lld und %1$@"],
    ])
    #expect(localizations.placeholderErrors() == ["de: a has placeholders [@] but English has [lld]"])
}

@Test("the catalog lists English keys with every translation, deterministically")
func catalog() throws {
    let localizations = Localizations(strings: [
        "en": ["b": "Bee", "a": "Ay"], "fr": ["a": "A", "stale": "old"],
    ])
    let data = try localizations.catalog()
    #expect(try data == localizations.catalog())
    let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(json["sourceLanguage"] as? String == "en")
    let strings = try #require(json["strings"] as? [String: [String: Any]])
    #expect(strings.keys.sorted() == ["a", "b"])
    let a = try #require(strings["a"]?["localizations"] as? [String: [String: [String: String]]])
    #expect(a["fr"]?["stringUnit"]?["value"] == "A")
    #expect(a["en"]?["stringUnit"]?["state"] == "translated")
}

@Test("Info.plist values go to their own catalog under the plist key, and aren't reported as unused")
func infoPlistCatalog() throws {
    let localizations = Localizations(strings: [
        "en": ["a": "Ay", "infoPlist.NSLocalNetworkUsageDescription": "Connects to servers"],
        "de": ["infoPlist.NSLocalNetworkUsageDescription": "Verbindet sich mit Servern"],
    ])
    let app = try #require(
        try JSONSerialization.jsonObject(with: localizations.catalog()) as? [String: Any])
    #expect((app["strings"] as? [String: Any])?.keys.sorted() == ["a"])
    let plist = try #require(
        try JSONSerialization.jsonObject(with: localizations.infoPlistCatalog()) as? [String: Any])
    let entries = try #require(plist["strings"] as? [String: [String: Any]])
    #expect(entries.keys.sorted() == ["NSLocalNetworkUsageDescription"])
    let values = try #require(
        entries["NSLocalNetworkUsageDescription"]?["localizations"] as? [String: [String: [String: String]]])
    #expect(values["de"]?["stringUnit"]?["value"] == "Verbindet sich mit Servern")
    let report = Checker.check(localizations, usages: [], englishKeys: [], catalogIsCurrent: true)
    #expect(report.warnings.allSatisfy { !$0.contains("infoPlist.") })
}

@Test("the scanner finds keyed calls, nested ones, and English-keyed leftovers")
func scanner() {
    let source = #"""
        // String(localized: "comment.ignored", defaultValue: "No")
        let a = String(localized: "overview.title", defaultValue: "\(count) collections")
        let b = String(
            localized: "overview.edit",
            defaultValue: "Edit \(name ?? String(localized: "overview.document", defaultValue: "Document"))")
        let c = String(localized: "Can't reach \(host)")
        let d = String(localized: "\(a) · \(b)")
        let e = String(localized: "overview.escaped", defaultValue: "Say \"hi\"\n\u{2014} ok")
        let f = String(localized: "overview.long", defaultValue: """
            Two
            lines
            """)
        """#
    let result = SourceScanner.scan(source, file: "F.swift")
    #expect(
        result.usages.map(\.key) == [
            "overview.title", "overview.document", "overview.edit", "overview.escaped", "overview.long",
        ])
    #expect(result.usages[0].defaultValue == "\u{FFFC} collections")
    #expect(result.usages[0].line == 2)
    #expect(result.usages[2].line == 4)  // the `localized:` line
    #expect(result.usages[3].defaultValue == "Say \"hi\"\n\u{2014} ok")
    #expect(result.usages[4].defaultValue == nil)
    #expect(result.englishKeys == [EnglishKey(text: "Can't reach \\(host)", file: "F.swift", line: 6)])
}

@Test("bare literals in SwiftUI text APIs are English keys; verbatim, data and comments are not")
func bareLiterals() {
    let source = #"""
        Text("Hello")
        Button("Delete \(name)", role: .destructive) {}
        SwiftUI.Label(
            "Close", systemImage: "xmark")
        view.help("Refresh the list").navigationTitle("Overview")
        Text(verbatim: "Bison")
        Text("\(count)")
        Picker("", selection: $x) {}
        Image("AppIcon")
        MyText("Fine")
        help("not a modifier")
        Text(String(localized: "a.b", defaultValue: "Fine"))
        // Text("commented")
        /* Text("block comment")
           Button("still a comment") */
        let s = "Text(\"in a string\")"
        Text("""
            Multi
            """)
        Section("Name \(String(localized: "a.c", defaultValue: "C"))") {}
        """#
    let result = SourceScanner.scan(source, file: "V.swift")
    #expect(
        result.englishKeys.map(\.text) == [
            "Hello", "Delete \\(name)", "Close", "Refresh the list", "Overview", "Multi",
            #"Name \(String(localized: "a.c", defaultValue: "C"))"#,
        ])
    #expect(result.englishKeys.map(\.line) == [1, 2, 3, 5, 5, 17, 20])
    #expect(result.usages.map(\.key) == ["a.b", "a.c"])
    #expect(result.usages.map(\.line) == [12, 20])
}

@Test("check reports missing keys, changed English, English keys, placeholders and a stale catalog")
func checker() {
    let localizations = Localizations(strings: [
        "en": ["a.one": "%lld rows", "a.two": "Two", "a.unused": "Unused"],
        "de": ["a.one": "%@ Zeilen", "a.old": "Alt"],
    ])
    let usages = [
        Usage(key: "a.one", defaultValue: "\u{FFFC} rows", file: "F", line: 1),
        Usage(key: "a.two", defaultValue: "Too", file: "F", line: 2),
        Usage(key: "a.three", defaultValue: "Three", file: "F", line: 3),
    ]
    let report = Checker.check(
        localizations, usages: usages, englishKeys: [EnglishKey(text: "Hello", file: "G", line: 9)],
        catalogIsCurrent: false)
    #expect(
        report.errors == [
            "Generated/Localizable.xcstrings or InfoPlist.xcstrings is out of date: run `make strings`",
            "F:2: a.two says “Too” in code but “Two” in en.json",
            "F:3: a.three is not in en.json",
            "G:9: “Hello” uses English as its key; use a dotted key with a defaultValue",
            "de: a.one has placeholders [@] but English has [lld]",
        ])
    #expect(
        report.warnings == [
            "1 keys in en.json aren't used in code: a.unused",
            "de.json lacks 2 keys (they show in English)",
            "de.json has 1 keys English doesn't: a.old",
        ])
    #expect(
        Checker.check(localizations, usages: [], englishKeys: [], catalogIsCurrent: true).errors
            == ["de: a.one has placeholders [@] but English has [lld]"])
}

@Test("the layout points at the app's and SuiteKit's strings and production sources")
func layout() throws {
    let root = try directory([:])
    let sources = root.appending(path: "Packages/BisonKit/Sources/X")
    try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
    try Data(#"let t = String(localized: "x.y", defaultValue: "Why")"#.utf8).write(
        to: sources.appending(path: "A.swift"))
    let layout = Layout(root: root)
    #expect(layout.localizationDirectories.map(\.lastPathComponent) == ["Localizations", "Localizations"])
    #expect(layout.catalog.path.hasSuffix("Generated/Localizable.xcstrings"))
    let scanned = try layout.scanSources()
    #expect(
        scanned.usages == [Usage(key: "x.y", defaultValue: "Why", file: "Packages/BisonKit/Sources/X/A.swift", line: 1)]
    )
}

@Test("the compiler's strings must match en.json exactly, specifier types included")
func compilerStrings() throws {
    let data = Data(
        #"""
        {"source": "/x/Overview.swift", "tables": {"Localizable": [
          {"key": "overview.count", "value": "%lld collections", "location": {"startingLine": 3}},
          {"key": "overview.size", "value": "%@ on disk", "location": {"startingLine": 4}},
          {"key": "overview.gone", "value": "Gone", "location": {"startingLine": 5}},
          {"key": "Hello %@", "location": {"startingLine": 6}},
          {"key": "%@, %@", "location": {"startingLine": 7}}
        ]}}
        """#.utf8)
    let strings = try CompilerStrings.parse(data)
    #expect(
        strings.count == 5
            && strings[0]
                == CompilerString(key: "overview.count", value: "%lld collections", file: "Overview.swift", line: 3)
    )
    let localizations = Localizations(strings: [
        "en": ["overview.count": "%lld collections", "overview.size": "%lld on disk"]
    ])
    #expect(
        CompilerStrings.errors(strings, against: localizations) == [
            "Overview.swift:4: overview.size is “%@ on disk” in code but “%lld on disk” in en.json",
            "Overview.swift:5: overview.gone is not in en.json",
            "Overview.swift:6: “Hello %@” uses English as its key",
        ])
    let empty = FileManager.default.temporaryDirectory.appending(path: "none-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
    #expect(throws: StringsError.self) { try CompilerStrings.load(from: empty) }
}
