import Foundation
import StringsCore

// build-strings          regenerate Generated/Localizable.xcstrings (and InfoPlist.xcstrings, from the `infoPlist.`
//                         keys) from Localizations/*.json
// build-strings check    verify the catalog is current and the code matches en.json (fails on errors)
// build-strings check-types <derived data>   compare en.json with the compiler's view of every string (exact
//                         specifier types); needs a build with SWIFT_EMIT_LOC_STRINGS=YES (`make strings-types`)
let layout = Layout(root: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
let command = CommandLine.arguments.dropFirst().first
let checking = command == "check"

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("build-strings: error: \(message)\n".utf8))
    exit(1)
}

do {
    let localizations = try Localizations.load(from: layout.localizationDirectories)
    let catalog = try localizations.catalog()
    let infoPlistCatalog = try localizations.infoPlistCatalog()
    let languages = localizations.strings.keys.sorted()
    if command == "check-types" {
        guard CommandLine.arguments.count > 2 else { fail("usage: build-strings check-types <derived data folder>") }
        let strings = try CompilerStrings.load(from: URL(fileURLWithPath: CommandLine.arguments[2]))
        let errors = CompilerStrings.errors(strings, against: localizations)
        errors.forEach { print("error: \($0)") }
        guard errors.isEmpty else { fail("\(errors.count) type errors") }
        print("✓ \(strings.count) compiled strings match en.json, specifier types included")
    } else if checking {
        let (usages, englishKeys) = try layout.scanSources()
        let current =
            (try? Data(contentsOf: layout.catalog)) == catalog
            && (try? Data(contentsOf: layout.infoPlistCatalog)) == infoPlistCatalog
        let report = Checker.check(localizations, usages: usages, englishKeys: englishKeys, catalogIsCurrent: current)
        report.warnings.forEach { print("warning: \($0)") }
        report.errors.forEach { print("error: \($0)") }
        guard report.errors.isEmpty else { fail("\(report.errors.count) localization errors") }
        print("✓ \(localizations.source.count) keys, \(usages.count) uses, \(languages.count) languages")
    } else {
        let placeholderErrors = localizations.placeholderErrors()
        placeholderErrors.forEach { print("error: \($0)") }
        guard placeholderErrors.isEmpty else { fail("fix the placeholders above first") }
        try FileManager.default.createDirectory(
            at: layout.catalog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try catalog.write(to: layout.catalog)
        try infoPlistCatalog.write(to: layout.infoPlistCatalog)
        print(
            "✓ \(localizations.source.count) keys × \(languages.count) languages [\(languages.joined(separator: ", "))]"
        )
    }
} catch {
    fail("\(error)")
}
