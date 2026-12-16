import BSONCore
import Foundation
import SuiteTestSupport
import Testing

/// Drives the BSON corpus (from the MongoDB C driver, Apache-2.0) through BSONCore.
struct Corpus {
    struct File: Decodable {
        let description: String
        let bsonType: String
        let testKey: String?
        let valid: [Valid]?
        let decodeErrors: [DecodeError]?
        let parseErrors: [ParseError]?
    }
    struct Valid: Decodable {
        let description: String
        let canonicalBson: String
        let canonicalExtjson: String
        let degenerateBson: String?
        let degenerateExtjson: String?
        let lossy: Bool?
    }
    struct DecodeError: Decodable {
        let description: String
        let bson: String
    }
    struct ParseError: Decodable {
        let description: String
        let string: String
    }

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    static let files: [String: File] = {
        guard let dir = Bundle.module.url(forResource: "bson-corpus", withExtension: nil),
            let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path)
        else { return [:] }
        var result: [String: File] = [:]
        for name in names where name.hasSuffix(".json") {
            if let data = try? Data(contentsOf: dir.appendingPathComponent(name)),
                let file = try? Self.decoder.decode(File.self, from: data)
            {
                result[name] = file
            }
        }
        return result
    }()

    struct Case: CustomTestStringConvertible, Sendable {
        let file: String
        let description: String
        let bytes: [UInt8]
        let degenerate: [UInt8]?
        let canonicalExtJSON: String
        let degenerateExtJSON: String?
        let lossy: Bool
        let testKey: String?
        var testDescription: String { "\(file): \(description)" }
    }

    static var validCases: [Case] {
        files.sorted { $0.key < $1.key }.flatMap { name, file in
            (file.valid ?? []).map {
                Case(
                    file: name, description: $0.description, bytes: hex($0.canonicalBson),
                    degenerate: $0.degenerateBson.map(hex), canonicalExtJSON: $0.canonicalExtjson,
                    degenerateExtJSON: $0.degenerateExtjson, lossy: $0.lossy ?? false, testKey: file.testKey)
            }
        }
    }

    static var decodeErrorCases: [Case] {
        files.sorted { $0.key < $1.key }.flatMap { name, file in
            (file.decodeErrors ?? []).map {
                Case(
                    file: name, description: $0.description, bytes: hex($0.bson), degenerate: nil,
                    canonicalExtJSON: "", degenerateExtJSON: nil, lossy: false, testKey: nil)
            }
        }
    }

    /// Decimal128 strings that must not parse (only the decimal128 files; top.json's are EJSON errors).
    static var decimalParseErrors: [String] {
        files.filter { $0.key.hasPrefix("decimal128") }.sorted { $0.key < $1.key }
            .flatMap { $0.value.parseErrors ?? [] }.map(\.string)
    }

    static func hex(_ string: String) -> [UInt8] {
        var bytes: [UInt8] = []
        var index = string.startIndex
        while index < string.endIndex {
            let next = string.index(index, offsetBy: 2)
            bytes.append(UInt8(string[index..<next], radix: 16) ?? 0)
            index = next
        }
        return bytes
    }

    /// The `$numberDecimal` string for the test key inside canonical/degenerate extended JSON.
    static func decimalString(_ extjson: String, key: String) -> String? {
        guard let data = extjson.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let value = object[key] as? [String: Any]
        else { return nil }
        return value["$numberDecimal"] as? String
    }
}

@Test("the corpus loaded")
func corpusLoaded() {
    #expect(Corpus.files.count >= 34)
    #expect(Corpus.validCases.count > 700)
}

@Test(
    "canonical BSON decodes, and re-encoding the decoded values reproduces the exact bytes",
    arguments: Corpus.validCases)
func canonicalRoundTrip(_ c: Corpus.Case) throws {
    let document = try BSONDocument(bytes: c.bytes)
    #expect(document.bytes == c.bytes)
    let rebuilt = try BSONDocument(document.map { ($0.key, $0.value) })
    #expect(rebuilt.bytes == c.bytes, "re-encoded bytes differ")
}

@Test(
    "degenerate BSON decodes and round-trips byte-exactly (Tallhorn never canonicalizes user data)",
    arguments: Corpus.validCases.filter { $0.degenerate != nil })
func degenerateRoundTrip(_ c: Corpus.Case) throws {
    let bytes = try #require(c.degenerate)
    let document = try BSONDocument(bytes: bytes)
    let rebuilt = try BSONDocument(document.map { ($0.key, $0.value) })
    #expect(rebuilt.bytes == bytes)
}

@Test("malformed BSON is rejected with an error, never a crash", arguments: Corpus.decodeErrorCases)
func decodeErrors(_ c: Corpus.Case) {
    #expect(throws: BSONError.self) { _ = try BSONDocument(bytes: c.bytes) }
}

@Test(
    "Decimal128 renders the spec's canonical string",
    arguments: Corpus.validCases.filter { $0.file.hasPrefix("decimal128") })
func decimalToString(_ c: Corpus.Case) throws {
    let document = try BSONDocument(bytes: c.bytes)
    guard case .decimal128(let value)? = document[c.testKey ?? "d"] else {
        Issue.record("no decimal value")
        return
    }
    let expected = try #require(Corpus.decimalString(c.canonicalExtJSON, key: c.testKey ?? "d"))
    #expect(value.description == expected)
}

@Test(
    "Decimal128 parses canonical and degenerate strings to the exact canonical bits",
    arguments: Corpus.validCases.filter { $0.file.hasPrefix("decimal128") && !$0.lossy })
func decimalFromString(_ c: Corpus.Case) throws {
    let document = try BSONDocument(bytes: c.bytes)
    guard case .decimal128(let expected)? = document[c.testKey ?? "d"] else {
        Issue.record("no decimal value")
        return
    }
    let canonical = try #require(Corpus.decimalString(c.canonicalExtJSON, key: c.testKey ?? "d"))
    if !expected.isNaN {  // NaN payloads aren't preserved through strings
        #expect(Decimal128(canonical) == expected, "\(canonical)")
    }
    if let degenerate = c.degenerateExtJSON.flatMap({ Corpus.decimalString($0, key: c.testKey ?? "d") }),
        !expected.isNaN
    {
        #expect(Decimal128(degenerate) == expected, "\(degenerate)")
    }
}

@Test(
    "strings that would need rounding or aren't numbers don't parse as Decimal128",
    arguments: Corpus.decimalParseErrors)
func decimalParseErrors(_ string: String) {
    #expect(Decimal128(string) == nil, "\(string)")
}
