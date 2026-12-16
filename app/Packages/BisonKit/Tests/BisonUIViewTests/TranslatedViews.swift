import AppKit
import BisonAXID
import BisonTestSupport
import Foundation
import ObjectiveC
import Testing

// The real views with a language's real texts. A package test has no string catalog, so its views show the English in
// the code. What a view shows is also up to the whole process: `String(localized:)` asks the main bundle, and macOS
// takes the reading direction and the height of a line from the Mac's languages, once. So a test that draws
// translations does it in a process of its own (`#expect(processExitsWith:)`), where nothing else runs.

/// Passes launch arguments, like `-AppleLocale ar_EG`, to a process that is already running, in memory. Most are read
/// once, when they're first needed, so this comes first in a process that runs only one test.
nonisolated func passLaunchArguments(_ arguments: [String: Any]) {
    let preferences = InMemoryDefaults()
    let all = preferences.volatileDomain(forName: UserDefaults.argumentDomain).merging(arguments) { $1 }
    preferences.setVolatileDomain(all, forName: UserDefaults.argumentDomain)
}

/// Makes this process one on a Mac with these languages in its settings, the first of them its own: the fonts, the
/// height of a line, the form of a symbol ("؟" in Arabic) and the reading direction follow. The texts don't; they come
/// from `Translation.show()`.
func setUpMac(languages: [String]) throws {
    let isRightToLeft = Translation.readsRightToLeft(languages[0])
    passLaunchArguments([
        "AppleLanguages": languages, "AppleLocale": languages[0],
        // Xcode's right-to-left launch option is these two: the direction follows the app's bundle, and a test has none.
        "AppleTextDirection": isRightToLeft, "NSForceRightToLeftWritingDirection": isRightToLeft,
    ])
    try #require(Locale.preferredLanguages == languages && Locale.current.identifier == languages[0])
    try #require((NSApplication.shared.userInterfaceLayoutDirection == .rightToLeft) == isRightToLeft)
}

/// One language's texts, from the files that the app's string catalog is made of.
nonisolated struct Translation {
    let language: String
    private let texts: [String: String]

    /// `app/`, five folders up from this file.
    private static let app = (1...5).reduce(URL(filePath: #filePath)) { url, _ in url.deletingLastPathComponent() }
    private static let folders = ["Localizations", "Packages/SuiteKit/Localizations"].map { app.appending(path: $0) }

    static func readsRightToLeft(_ language: String) -> Bool {
        Locale.Language(identifier: language).characterDirection == .rightToLeft
    }

    /// Every language of the app that reads in the same direction as this one.
    static func all(readingLike language: String) throws -> [Translation] {
        let files = try FileManager.default.contentsOfDirectory(at: folders[0], includingPropertiesForKeys: nil)
        let languages = files.filter { $0.pathExtension == "json" }.map { $0.deletingPathExtension().lastPathComponent }
        try #require(languages.count >= 36)
        return try languages.filter { readsRightToLeft($0) == readsRightToLeft(language) }.sorted().map(Self.init)
    }

    init(_ language: String) throws {
        var texts: [String: String] = [:]
        func add(_ value: Any, _ path: [String] = []) {
            if let text = value as? String { texts[path.joined(separator: ".")] = text }
            for (key, value) in value as? [String: Any] ?? [:] { add(value, path + [key]) }
        }
        for folder in Self.folders {
            add(try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: "\(language).json"))))
        }
        self.language = language
        self.texts = texts
    }

    /// The text of a key, with `arguments` where the translation wants them. In a text that reads from right to left,
    /// Foundation sets each one apart with two invisible marks, so that "1.4.0" keeps its order.
    func text(_ key: String, _ arguments: String...) throws -> String {
        let placed = Self.readsRightToLeft(language) ? arguments.map { "\u{2068}\($0)\u{2069}" } : arguments
        return String(format: try #require(texts[key], "\(language) has no \(key)"), arguments: placed)
    }

    /// Makes this the language of every view drawn from now on in this process, which must be the test's own: what the
    /// app asks its main bundle for is looked up in one that has these texts, where an app's bundle has them.
    func show() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "bison-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let strings = folder.appending(path: "\(language).lproj")
        try FileManager.default.createDirectory(at: strings, withIntermediateDirectories: true)
        try PropertyListEncoder().encode(texts).write(to: strings.appending(path: "Localizable.strings"))

        let bundle = try #require(Bundle(url: folder))
        let main = try #require(class_getClassMethod(Bundle.self, #selector(getter: Bundle.main)))
        let answer: @convention(block) (AnyObject) -> Bundle = { _ in bundle }
        method_setImplementation(main, imp_implementationWithBlock(answer))
        // This reads the whole file, which can then go.
        try #require(
            String(localized: "updates.later", defaultValue: "Later") == texts["updates.later"],
            "the texts in \(language) don't show")
    }
}

extension UpdateStripCase {
    /// The strip's texts in a language, as `texts` has them in English.
    func texts(in translation: Translation) throws -> [String] {
        switch self {
        case .updateQuestion:
            [try translation.text("updates.question"), try translation.text("updates.dailyCheckExplanation")]
        case .updateChecking: [try translation.text("updates.checking")]
        case .updateAvailable:
            [
                try translation.text("updates.available", "1.4.0"),
                try translation.text("updates.availableMessage", "1.3.0"),
            ]
        case .updateNewest: [try translation.text("updates.newest", "1.3.0")]
        case .updateNeedsSystem:
            [
                try translation.text("updates.needsNewerSystem", "2.0.0", "28.0"),
                try translation.text("updates.youHave", "1.3.0"),
            ]
        case .updateFailed: [try translation.text("updates.failed"), try translation.text("updates.failedMessage")]
        }
    }

    /// Its buttons in a language, as `buttons` has them in English.
    func buttons(in translation: Translation) throws -> [[String]] {
        let keys: [String: String] = [
            AXID.Updates.dontCheck: "updates.dontCheck", AXID.Updates.checkDaily: "updates.checkDaily",
            AXID.Updates.later: "updates.later", AXID.Updates.download: "updates.download",
            AXID.Updates.cancel: "common.cancel", AXID.Updates.tryAgain: "common.tryAgain",
            AXID.Updates.dismiss: "common.dismiss",
        ]
        return try buttons.map { [$0[0], try translation.text(try #require(keys[$0[0]]))] }
    }
}
