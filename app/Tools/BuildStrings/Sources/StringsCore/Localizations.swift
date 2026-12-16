import Foundation

/// A problem that stops generation or fails `check`.
public struct StringsError: Error, CustomStringConvertible, Equatable {
    public var description: String
    public init(_ description: String) { self.description = description }
}

/// Every language's strings, flattened to dotted keys: language → key → value.
public struct Localizations: Equatable {
    public static let sourceLanguage = "en"
    public var strings: [String: [String: String]]

    public init(strings: [String: [String: String]]) { self.strings = strings }

    /// Reads `<language>.json` from each directory and merges them. A key may come from only one directory: the
    /// app's own strings and SuiteKit's shared strings must never overlap.
    public static func load(from directories: [URL]) throws -> Localizations {
        var strings: [String: [String: String]] = [:]
        var origin: [String: URL] = [:]
        for directory in directories {
            let files =
                ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "json" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            for file in files {
                let language = file.deletingPathExtension().lastPathComponent
                let flat = try flatten(file)
                for (key, value) in flat {
                    if strings[language]?[key] != nil, language == sourceLanguage {
                        throw StringsError(
                            "\(key) is defined in both \(origin[key]?.path ?? "?") and \(file.path)")
                    }
                    strings[language, default: [:]][key] = value
                    if language == sourceLanguage { origin[key] = file }
                }
            }
        }
        guard strings[sourceLanguage] != nil else {
            throw StringsError("\(sourceLanguage).json (the source language) is missing")
        }
        return Localizations(strings: strings)
    }

    static func flatten(_ file: URL) throws -> [String: String] {
        let json: Any
        do {
            json = try JSONSerialization.jsonObject(with: Data(contentsOf: file))
        } catch {
            throw StringsError("\(file.lastPathComponent) is not valid JSON: \(error.localizedDescription)")
        }
        var result: [String: String] = [:]
        try flatten(json, prefix: "", file: file.lastPathComponent, into: &result)
        return result
    }

    static func flatten(_ json: Any, prefix: String, file: String, into result: inout [String: String]) throws {
        guard let object = json as? [String: Any] else {
            throw StringsError("\(file): expected an object at “\(prefix)”")
        }
        for (key, value) in object {
            let full = prefix.isEmpty ? key : "\(prefix).\(key)"
            if let string = value as? String {
                result[full] = string
            } else if value is [String: Any] {
                try flatten(value, prefix: full, file: file, into: &result)
            } else {
                throw StringsError("\(file): “\(full)” must be a string or an object")
            }
        }
    }

    public var source: [String: String] { strings[Self.sourceLanguage] ?? [:] }

    /// Keys a language lacks (they fall back to English) and keys it has that English doesn't (stale).
    public func drift(of language: String) -> (missing: [String], stale: [String]) {
        let keys = Set(strings[language]?.keys.map { $0 } ?? [])
        let source = Set(self.source.keys)
        return (source.subtracting(keys).sorted(), keys.subtracting(source).sorted())
    }

    /// Translations whose placeholders don't match the English ones: they would format the wrong values or crash.
    public func placeholderErrors() -> [String] {
        var errors: [String] = []
        for (language, values) in strings.sorted(by: { $0.key < $1.key }) where language != Self.sourceLanguage {
            for (key, value) in values.sorted(by: { $0.key < $1.key }) {
                guard let english = source[key] else { continue }
                if Placeholders.types(in: value) != Placeholders.types(in: english) {
                    errors.append(
                        "\(language): \(key) has placeholders \(Placeholders.list(value)) but English has \(Placeholders.list(english))"
                    )
                }
            }
        }
        return errors
    }

    /// Keys under this area are Info.plist values (`infoPlist.NSLocalNetworkUsageDescription`): they go to
    /// `InfoPlist.xcstrings` under the plist key, not to the app's catalog.
    public static let infoPlistPrefix = "infoPlist."

    /// The String Catalog, as Xcode reads it. Every language's value is marked translated; keys come only from
    /// English, so a stale translation never reaches the app.
    public func catalog() throws -> Data {
        try catalog(keys: source.keys.filter { !$0.hasPrefix(Self.infoPlistPrefix) }) { $0 }
    }

    /// The Info.plist catalog: the `infoPlist.` keys, named by their plist key.
    public func infoPlistCatalog() throws -> Data {
        try catalog(keys: source.keys.filter { $0.hasPrefix(Self.infoPlistPrefix) }) {
            String($0.dropFirst(Self.infoPlistPrefix.count))
        }
    }

    private func catalog(keys: some Sequence<String>, name: (String) -> String) throws -> Data {
        var entries: [String: Any] = [:]
        for key in keys.sorted() {
            var localizations: [String: Any] = [:]
            for language in strings.keys.sorted() {
                guard let value = strings[language]?[key] else { continue }
                localizations[language] = ["stringUnit": ["state": "translated", "value": value]]
            }
            entries[name(key)] = ["extractionState": "manual", "localizations": localizations]
        }
        let catalog: [String: Any] = ["sourceLanguage": Self.sourceLanguage, "strings": entries, "version": "1.0"]
        var data = try JSONSerialization.data(withJSONObject: catalog, options: [.prettyPrinted, .sortedKeys])
        data.append(0x0A)
        return data
    }
}

/// printf-style format specifiers, as Swift's String(localized:) produces them.
public enum Placeholders {
    nonisolated(unsafe) static let pattern = /%(?:(\d+)\$)?(lld|llu|ld|lu|d|u|@|lf|f|g|e|%)/
    // `nonisolated(unsafe)`: a Regex literal is immutable after creation; it's only ever read.

    /// The argument types in argument order (positional specifiers are put back in order).
    public static func types(in value: String) -> [String] {
        var sequential: [String] = []
        var positional: [Int: String] = [:]
        for match in value.matches(of: pattern) {
            let type = String(match.output.2)
            if type == "%" { continue }
            if let index = match.output.1.flatMap({ Int($0) }) {
                positional[index] = type
            } else {
                sequential.append(type)
            }
        }
        return positional.isEmpty ? sequential : positional.keys.sorted().compactMap { positional[$0] }
    }

    static func list(_ value: String) -> String { "[" + types(in: value).joined(separator: ", ") + "]" }

    /// The text with every placeholder replaced by one marker, for comparing against a Swift literal.
    public static func skeleton(_ value: String) -> String {
        value.replacing(pattern) { match in match.output.2 == "%" ? "%" : "\u{FFFC}" }
    }
}
