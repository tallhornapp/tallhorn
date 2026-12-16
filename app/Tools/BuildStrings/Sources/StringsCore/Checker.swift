import Foundation

/// What `build-strings check` verifies, so a mistake fails the build instead of shipping English (or a crash).
public struct CheckReport: Equatable {
    public var errors: [String] = []
    public var warnings: [String] = []
    public init() {}
}

public enum Checker {
    /// - Parameters:
    ///   - usages: every `localized: "key", defaultValue:` in the code.
    ///   - englishKeys: calls that still use English text as the key.
    public static func check(
        _ localizations: Localizations, usages: [Usage], englishKeys: [EnglishKey], catalogIsCurrent: Bool
    ) -> CheckReport {
        var report = CheckReport()
        let source = localizations.source
        if !catalogIsCurrent {
            report.errors.append(
                "Generated/Localizable.xcstrings or InfoPlist.xcstrings is out of date: run `make strings`")
        }
        for usage in usages {
            guard let english = source[usage.key] else {
                report.errors.append("\(usage.file):\(usage.line): \(usage.key) is not in en.json")
                continue
            }
            if let value = usage.defaultValue, value != Placeholders.skeleton(english) {
                report.errors.append(
                    "\(usage.file):\(usage.line): \(usage.key) says “\(value)” in code but “\(english)” in en.json")
            }
        }
        for english in englishKeys {
            report.errors.append(
                "\(english.file):\(english.line): “\(english.text)” uses English as its key; "
                    + "use a dotted key with a defaultValue")
        }
        report.errors += localizations.placeholderErrors()
        let used = Set(usages.map(\.key))
        // Info.plist values are read by the system, not by code.
        let unused = source.keys.filter { !used.contains($0) && !$0.hasPrefix(Localizations.infoPlistPrefix) }.sorted()
        if !unused.isEmpty {
            report.warnings.append(
                "\(unused.count) keys in en.json aren't used in code: \(unused.prefix(8).joined(separator: ", "))")
        }
        for language in localizations.strings.keys.sorted() where language != Localizations.sourceLanguage {
            let drift = localizations.drift(of: language)
            if !drift.missing.isEmpty {
                report.warnings.append("\(language).json lacks \(drift.missing.count) keys (they show in English)")
            }
            if !drift.stale.isEmpty {
                report.warnings.append(
                    "\(language).json has \(drift.stale.count) keys English doesn't: \(drift.stale.prefix(5).joined(separator: ", "))"
                )
            }
        }
        return report
    }
}

/// The repository layout the tool works on, relative to `app/`.
public struct Layout {
    public var root: URL
    public init(root: URL) { self.root = root }

    /// The app's strings, then SuiteKit's shared ones (keys under `suite.`).
    public var localizationDirectories: [URL] {
        [root.appending(path: "Localizations"), root.appending(path: "Packages/SuiteKit/Localizations")]
    }
    public var catalog: URL { root.appending(path: "Generated/Localizable.xcstrings") }
    public var infoPlistCatalog: URL { root.appending(path: "Generated/InfoPlist.xcstrings") }
    /// Production sources; tests may use literals freely.
    public var sourceDirectories: [URL] {
        [
            root.appending(path: "Apps/Bison"), root.appending(path: "Packages/SuiteKit/Sources"),
            root.appending(path: "Packages/MongoKit/Sources"), root.appending(path: "Packages/BisonKit/Sources"),
        ]
    }

    public func swiftFiles() -> [URL] {
        sourceDirectories.flatMap { directory -> [URL] in
            let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)
            return (enumerator?.allObjects as? [URL] ?? []).filter { $0.pathExtension == "swift" }
        }
        .sorted { $0.path < $1.path }
    }

    public func scanSources() throws -> (usages: [Usage], englishKeys: [EnglishKey]) {
        var usages: [Usage] = []
        var english: [EnglishKey] = []
        for file in swiftFiles() {
            // Resolve symlinks on both sides (/var vs /private/var) before making the path relative.
            let base = root.resolvingSymlinksInPath().path + "/"
            let relative = file.resolvingSymlinksInPath().path.replacingOccurrences(of: base, with: "")
            let result = SourceScanner.scan(try String(contentsOf: file, encoding: .utf8), file: relative)
            usages += result.usages
            english += result.englishKeys
        }
        return (usages, english)
    }
}
