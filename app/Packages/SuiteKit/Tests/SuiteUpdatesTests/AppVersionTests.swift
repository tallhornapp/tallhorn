import SuiteTestSupport
import SuiteUpdates
import Testing

@Test("1.10.0 is newer than 1.9.9", .spec("UPD-01"))
func tenIsNewerThanNine() throws {
    let nine = try #require(AppVersion("1.9.9"))
    let ten = try #require(AppVersion("1.10.0"))
    #expect(ten > nine)
    #expect(!(nine > ten))
    #expect(ten != nine)
}

@Test("1.4 equals 1.4.0, and hashes the same", .spec("UPD-01"))
func missingThirdNumberIsZero() throws {
    let short = try #require(AppVersion("1.4"))
    let long = try #require(AppVersion("1.4.0"))
    #expect(short == long)
    #expect(short.hashValue == long.hashValue)
    #expect(Set([short, long]).count == 1)
    // Equal means neither is newer: otherwise 1.4.0 would be offered to someone who has 1.4.
    #expect(!(short < long))
    #expect(!(long < short))
}

@Test(
    "versions compare number by number, the first one first", .spec("UPD-01"),
    arguments: [
        ("1.2.9", "1.3.0"),
        ("1.3.0", "1.4.0"),
        ("1.4", "1.4.1"),
        ("1.4.1", "1.5"),
        ("1.4.9", "1.4.10"),
        ("1.4", "1.40"),
        ("1.9999.9999", "2.0"),
        ("9.9", "10.0"),
    ])
func ordering(older: String, newer: String) throws {
    let older = try #require(AppVersion(older))
    let newer = try #require(AppVersion(newer))
    #expect(newer > older)
    #expect(!(older > newer))
    #expect(newer != older)
}

@Test(
    "accepts two or three numbers of one to four digits, and keeps them as written", .spec("UPD-01"),
    arguments: ["1.4", "1.4.0", "0.1", "0.0.0", "15.0", "10.20.30", "9999.9999.9999"])
func keepsItsText(text: String) throws {
    let version = try #require(AppVersion(text))
    #expect(version.description == text)
    #expect("\(version)" == text)
}

@Test(
    "refuses anything but two or three short numbers", .spec("UPD-01", "UPD-02"),
    arguments: [
        // Too few, too many or missing numbers.
        "", ".", "1", "1.2.3.4", "1.4.", ".1.4", "1..4",
        // Too long, or a leading zero.
        "99999.0", "1.99999", "1.4.10000", "1.04", "01.4", "1.4.00",
        // Text around or inside the numbers.
        "1.4.0-beta", "1.4.0 <b>", "v1.4.0", "1.4b", "1,4", "1.0x4",
        // Signs, which `Int("+4")` and `Int("-4")` would take.
        "+1.4", "1.+4", "1.-4",
        // Spaces and line breaks, which a trimming parser or a pattern ending in `$` would let through.
        " 1.4", "1.4 ", "1. 4", "1.4\n",
        // Digits of other scripts (Arabic, Devanagari, full width), and a digit with a combining mark.
        "١.٤.٠", "१.४.०", "１.４.０", "1.4\u{301}",
    ])
func refusesOtherText(text: String) {
    #expect(AppVersion(text) == nil)
}
