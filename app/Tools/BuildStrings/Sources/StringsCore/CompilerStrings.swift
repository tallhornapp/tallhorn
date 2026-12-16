import Foundation

/// One string the compiler found, from the `.stringsdata` files a build writes with `SWIFT_EMIT_LOC_STRINGS=YES`.
/// Unlike the source scanner it knows each interpolation's type, so it catches `%@` written where the code passes an
/// `Int` (`%lld`): a mismatch that would format garbage or crash at runtime in every translation.
public struct CompilerString: Equatable {
    public var key: String
    /// The English with exact specifiers; nil for a call that uses English as its key.
    public var value: String?
    public var file: String
    public var line: Int

    public init(key: String, value: String?, file: String, line: Int) {
        self.key = key
        self.value = value
        self.file = file
        self.line = line
    }
}

public enum CompilerStrings {
    /// Every `.stringsdata` under `directory` (a derived data folder).
    public static func load(from directory: URL) throws -> [CompilerString] {
        let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)
        let files = (enumerator?.allObjects as? [URL] ?? []).filter { $0.pathExtension == "stringsdata" }
        guard !files.isEmpty else {
            throw StringsError("no .stringsdata in \(directory.path): build with SWIFT_EMIT_LOC_STRINGS=YES first")
        }
        return try files.flatMap { try parse(Data(contentsOf: $0)) }
    }

    static func parse(_ data: Data) throws -> [CompilerString] {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let tables = json["tables"] as? [String: [[String: Any]]]
        else { return [] }
        let source = (json["source"] as? String).map { URL(fileURLWithPath: $0).lastPathComponent } ?? "?"
        return tables.values.flatMap { entries in
            entries.compactMap { entry -> CompilerString? in
                guard let key = entry["key"] as? String else { return nil }
                let line = (entry["location"] as? [String: Any])?["startingLine"] as? Int ?? 0
                return CompilerString(key: key, value: entry["value"] as? String, file: source, line: line)
            }
        }
    }

    /// Errors for keys English lacks, English that differs from what the compiler sees (including specifier types),
    /// and English-keyed calls. Strings without letters (`"\(a), \(b)"`) aren't translatable and are ignored.
    public static func errors(_ strings: [CompilerString], against localizations: Localizations) -> [String] {
        let source = localizations.source
        var errors: Set<String> = []
        for string in strings {
            let place = "\(string.file):\(string.line)"
            guard let value = string.value else {
                if Placeholders.skeleton(string.key).contains(where: \.isLetter) {
                    errors.insert("\(place): “\(string.key)” uses English as its key")
                }
                continue
            }
            guard let english = source[string.key] else {
                errors.insert("\(place): \(string.key) is not in en.json")
                continue
            }
            if english != value {
                errors.insert("\(place): \(string.key) is “\(value)” in code but “\(english)” in en.json")
            }
        }
        return errors.sorted()
    }
}
