import Foundation
import SuiteTestSupport
import SuiteUpdates
import Testing

@Test("reads the version and the minimum macOS", .spec("UPD-01"))
func readsBothVersions() throws {
    let release = try LatestRelease(json: Data(#"{"minimumMacOS":"15.0","version":"1.4.0"}"#.utf8))
    // The texts, not only the values: 1.4 and 1.4.0 are equal, and the app shows the text.
    #expect(release.version.description == "1.4.0")
    #expect(release.minimumMacOS?.description == "15.0")
}

@Test(
    "a missing or null minimum macOS means the file doesn't say", .spec("UPD-02"),
    arguments: [#"{"version":"1.4.0"}"#, #"{"version":"1.4.0","minimumMacOS":null}"#])
func minimumIsOptional(json: String) throws {
    let release = try LatestRelease(json: Data(json.utf8))
    #expect(release.version.description == "1.4.0")
    #expect(release.minimumMacOS == nil)
}

@Test("ignores members it doesn't know", .spec("UPD-02"))
func ignoresUnknownMembers() throws {
    let json = #"""
        {
          "url": "https://example.com/other.dmg",
          "notes": {"text": "<b>Install this</b>", "versions": ["9.9.9"]},
          "version": "1.4.0",
          "build": 202612150900,
          "minimumMacOS": "15.0",
          "critical": true
        }
        """#
    let plain = try LatestRelease(json: Data(#"{"minimumMacOS":"15.0","version":"1.4.0"}"#.utf8))
    #expect(try LatestRelease(json: Data(json.utf8)) == plain)
}

@Test(
    "refuses what isn't a release", .spec("UPD-02"),
    arguments: [
        // Not JSON.
        "", "1.4.0", "<!doctype html><title>1.4.0</title>", #"{"version":"1.4.0""#, #"{"version":"1.4.0"} 1.4.0"#,
        // JSON, but not an object.
        "[]", #"["1.4.0"]"#, #"[{"version":"1.4.0"}]"#, #""1.4.0""#, "null",
        // No version.
        "{}", #"{"minimumMacOS":"15.0"}"#, #"{"release":{"version":"1.4.0"}}"#,
        // A version that isn't text.
        #"{"version":1.4}"#, #"{"version":null}"#, #"{"version":["1.4.0"]}"#, #"{"version":{"number":"1.4.0"}}"#,
        // A minimum macOS that isn't text.
        #"{"version":"1.4.0","minimumMacOS":15.0}"#, #"{"version":"1.4.0","minimumMacOS":false}"#,
        #"{"version":"1.4.0","minimumMacOS":["15.0"]}"#,
    ])
func refusesOtherAnswers(json: String) {
    #expect(throws: UpdateCheckError.invalid) { try LatestRelease(json: Data(json.utf8)) }
}

/// Texts from AC10 that aren't versions, and the empty one.
private let notVersions = ["", "1", "1.4.0 <b>", "1.4.0-beta", "99999.0", "١.٤.٠"]

@Test("refuses a version that isn't two or three short numbers", .spec("UPD-02"), arguments: notVersions)
func refusesInvalidVersion(text: String) {
    let json = #"{"minimumMacOS":"15.0","version":"\#(text)"}"#
    #expect(throws: UpdateCheckError.invalid) { try LatestRelease(json: Data(json.utf8)) }
}

/// The version is fine here: reading the bad minimum as "doesn't say" would offer a version this Mac may not run.
@Test("an invalid minimum macOS refuses the whole answer", .spec("UPD-02"), arguments: notVersions)
func refusesInvalidMinimum(text: String) {
    let json = #"{"minimumMacOS":"\#(text)","version":"1.4.0"}"#
    #expect(throws: UpdateCheckError.invalid) { try LatestRelease(json: Data(json.utf8)) }
}

@Test("refuses bytes that aren't text", .spec("UPD-02"))
func refusesBrokenText() {
    let json = Data(#"{"version":"1.4.0"#.utf8) + [0xFF] + Data(#""}"#.utf8)
    #expect(throws: UpdateCheckError.invalid) { try LatestRelease(json: json) }
}
