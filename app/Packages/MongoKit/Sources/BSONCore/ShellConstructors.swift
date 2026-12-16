import Foundation

/// Why a constructor call or Extended JSON wrapper couldn't produce a value. `argument` points at the
/// offending argument so the editor underlines just that.
struct ShellConversionError: Error {
    var message: String
    var argument: Int?

    init(_ message: String, argument: Int? = nil) {
        self.message = message
        self.argument = argument
    }
}

/// The mongosh BSON constructors and Extended JSON wrappers, as pure functions of already-parsed values.
struct ShellConstructors {
    typealias Argument = (value: BSONValue, decimalText: String?)

    /// Constructor names, spelled (and cased) as mongosh and the js-bson classes spell them.
    static let names: Set<String> = [
        "ObjectId", "ObjectID", "ISODate", "Date", "NumberLong", "Long", "NumberInt", "Int32", "NumberDecimal",
        "Decimal128", "Double", "UUID", "BinData", "HexData", "MD5", "Timestamp", "MinKey", "MaxKey", "RegExp",
        "BSONRegExp", "Code", "DBRef", "DBPointer",
    ]

    let options: ShellParser.Options

    func call(_ name: String, _ args: [Argument]) throws(ShellConversionError) -> BSONValue {
        // `expected` is a whole sentence ("NumberLong expects an integer…"), so it translates as one.
        func arity(_ allowed: ClosedRange<Int>, _ expected: String) throws(ShellConversionError) {
            guard allowed.contains(args.count) else { throw ShellConversionError(expected) }
        }
        func string(_ index: Int, _ expected: String) throws(ShellConversionError) -> String {
            guard case .string(let s) = args[index].value else {
                throw ShellConversionError(expected, argument: index)
            }
            return s
        }
        switch name {
        case "ObjectId", "ObjectID":
            let usage = String(
                localized: "shellConstructors.expectsA24CharacterHex",
                defaultValue: "\(name) expects a 24-character hex string")
            try arity(0...1, usage)
            guard !args.isEmpty else { return .objectId(options.makeObjectId()) }
            guard let id = ObjectId(hex: try string(0, usage)) else {
                throw ShellConversionError(
                    String(
                        localized: "shellConstructors.invalidObjectidMustBe24",
                        defaultValue: "Invalid ObjectId: must be 24 hex characters"), argument: 0)
            }
            return .objectId(id)
        case "ISODate", "Date":
            return try date(name, args)
        case "NumberLong", "Long":
            try arity(
                0...1,
                String(
                    localized: "shellConstructors.expectsAnIntegerOrA",
                    defaultValue: "\(name) expects an integer or a string such as \"123\""))
            guard let first = args.first else { return .int64(0) }
            guard let value = Self.integer(first.value) else {
                throw ShellConversionError(
                    String(
                        localized: "shellConstructors.expectsInt64",
                        defaultValue: "\(name) expects an integer in the int64 range"), argument: 0)
            }
            return .int64(value)
        case "NumberInt", "Int32":
            try arity(
                0...1,
                String(
                    localized: "shellConstructors.expectsAnIntegerOrA",
                    defaultValue: "\(name) expects an integer or a string such as \"123\""))
            guard let first = args.first else { return .int32(0) }
            guard let value = Self.integer(first.value).flatMap({ Int32(exactly: $0) }) else {
                throw ShellConversionError(
                    String(
                        localized: "shellConstructors.expectsInt32",
                        defaultValue: "\(name) expects an integer between -2147483648 and 2147483647"), argument: 0)
            }
            return .int32(value)
        case "NumberDecimal", "Decimal128":
            try arity(
                0...1,
                String(
                    localized: "shellConstructors.expectsADecimalStringSuch",
                    defaultValue: "\(name) expects a decimal string such as \"1.10\""))
            guard let first = args.first else {
                return .decimal128(Decimal128(sign: false, exponent: 0, significand: 0))
            }
            let text: String? =
                if case .string(let s) = first.value { s } else { first.decimalText }
            guard let text, let decimal = Decimal128(text) else {
                throw ShellConversionError(
                    String(
                        localized: "shellConstructors.invalidDecimal",
                        defaultValue: "Invalid decimal: expected a number with at most 34 significant digits"),
                    argument: 0)
            }
            return .decimal128(decimal)
        case "Double":
            try arity(
                1...1, String(localized: "shellConstructors.expectsANumber", defaultValue: "\(name) expects a number"))
            switch args[0].value {
            case .double(let d): return .double(d)
            case .int32(let i): return .double(Double(i))
            case .int64(let i): return .double(Double(i))
            case .string(let s):
                guard let d = Self.double(s) else {
                    throw ShellConversionError(
                        String(localized: "shellConstructors.invalidDouble", defaultValue: "Invalid double"),
                        argument: 0)
                }
                return .double(d)
            default:
                throw ShellConversionError(
                    String(
                        localized: "shellConstructors.doubleExpectsANumber", defaultValue: "Double expects a number"),
                    argument: 0)
            }
        case "UUID":
            try arity(
                0...1,
                String(
                    localized: "shellConstructors.expectsAUuidStringSuch",
                    defaultValue: "\(name) expects a UUID string such as \"00112233-4455-6677-8899-aabbccddeeff\""))
            guard !args.isEmpty else { return .binary(BSONBinary(subtype: BSONBinary.uuid, data: options.makeUUID())) }
            guard
                let bytes = Self.uuid(
                    try string(
                        0,
                        String(
                            localized: "shellConstructors.expectsAUuidString",
                            defaultValue: "\(name) expects a UUID string")))
            else {
                throw ShellConversionError(
                    String(
                        localized: "shellConstructors.invalidUuidExpected32Hex",
                        defaultValue: "Invalid UUID: expected 32 hex digits"), argument: 0)
            }
            return .binary(BSONBinary(subtype: BSONBinary.uuid, data: bytes))
        case "BinData", "HexData":
            let isHex = name == "HexData"
            let usage =
                isHex
                ? String(
                    localized: "shellConstructors.expectsSubtypeAndHex",
                    defaultValue: "\(name) expects a subtype and a hex string")
                : String(
                    localized: "shellConstructors.expectsSubtypeAndBase64",
                    defaultValue: "\(name) expects a subtype and a base64 string")
            try arity(2...2, usage)
            guard let subtype = Self.integer(args[0].value).flatMap({ UInt8(exactly: $0) }) else {
                throw ShellConversionError(
                    String(
                        localized: "shellConstructors.binarySubtypeMustBeBetween",
                        defaultValue: "Binary subtype must be between 0 and 255"), argument: 0)
            }
            let payload = try string(1, usage)
            guard let data = isHex ? Self.hex(payload) : Self.base64(payload) else {
                throw ShellConversionError(
                    isHex
                        ? String(localized: "shellConstructors.invalidHexData", defaultValue: "Invalid hex data")
                        : String(localized: "shellConstructors.invalidBase64Data", defaultValue: "Invalid base64 data"),
                    argument: 1)
            }
            return .binary(BSONBinary(subtype: subtype, data: data))
        case "MD5":
            try arity(
                1...1,
                String(
                    localized: "shellConstructors.expectsA32CharacterHex",
                    defaultValue: "\(name) expects a 32-character hex string"))
            guard
                let data = Self.hex(
                    try string(
                        0,
                        String(
                            localized: "shellConstructors.expectsA32CharacterHex",
                            defaultValue: "\(name) expects a 32-character hex string"))), data.count == 16
            else {
                throw ShellConversionError(
                    String(
                        localized: "shellConstructors.invalidMd5MustBe32",
                        defaultValue: "Invalid MD5: must be 32 hex characters"), argument: 0)
            }
            return .binary(BSONBinary(subtype: BSONBinary.md5, data: data))
        case "Timestamp":
            return try timestamp(args)
        case "MinKey", "MaxKey":
            try arity(
                0...0,
                String(localized: "shellConstructors.expectsNoArguments", defaultValue: "\(name) expects no arguments"))
            return name == "MinKey" ? .minKey : .maxKey
        case "RegExp", "BSONRegExp":
            return try regex(name, args)
        case "Code":
            try arity(
                1...2,
                String(
                    localized: "shellConstructors.expectsACodeStringAnd",
                    defaultValue: "\(name) expects a code string and an optional scope document"))
            let code = try string(
                0,
                String(localized: "shellConstructors.expectsACodeString", defaultValue: "\(name) expects a code string")
            )
            guard args.count == 2 else { return .code(code) }
            guard case .document(let scope) = args[1].value else {
                throw ShellConversionError(
                    String(
                        localized: "shellConstructors.codeScopeMustBeA", defaultValue: "Code scope must be a document"),
                    argument: 1)
            }
            return .codeWithScope(code: code, scope: scope)
        case "DBRef":
            try arity(
                2...3,
                String(
                    localized: "shellConstructors.expectsACollectionNameAn",
                    defaultValue: "\(name) expects a collection name, an id and an optional database name"))
            var elements: [(String, BSONValue)] = [
                (
                    "$ref",
                    .string(
                        try string(
                            0,
                            String(
                                localized: "shellConstructors.expectsACollectionName",
                                defaultValue: "\(name) expects a collection name")))
                ), ("$id", args[1].value),
            ]
            if args.count == 3 {
                elements.append(
                    (
                        "$db",
                        .string(
                            try string(
                                2,
                                String(
                                    localized: "shellConstructors.expectsADatabaseName",
                                    defaultValue: "\(name) expects a database name")))
                    ))
            }
            return .document((try? BSONDocument(elements)) ?? BSONDocument())
        default:  // "DBPointer"
            try arity(
                2...2,
                String(
                    localized: "shellConstructors.expectsANamespaceStringAnd",
                    defaultValue: "\(name) expects a namespace string and an ObjectId"))
            let namespace = try string(
                0,
                String(
                    localized: "shellConstructors.expectsANamespaceStringAnd",
                    defaultValue: "\(name) expects a namespace string and an ObjectId"))
            guard case .objectId(let id) = args[1].value else {
                throw ShellConversionError(
                    String(
                        localized: "shellConstructors.dbpointerExpectsAnObjectid",
                        defaultValue: "DBPointer expects an ObjectId"), argument: 1)
            }
            return .dbPointer(namespace: namespace, id: id)
        }
    }

    private func date(_ name: String, _ args: [Argument]) throws(ShellConversionError) -> BSONValue {
        guard args.count <= 1 else {
            throw ShellConversionError(
                String(
                    localized: "shellConstructors.severalDateArguments",
                    defaultValue: "\(name) with several arguments isn't supported; use ISODate(\"…\")"))
        }
        guard let first = args.first else { return .date(options.now()) }
        switch first.value {
        case .string(let s):
            guard let ms = ISODateParser.milliseconds(s) else {
                throw ShellConversionError(
                    String(
                        localized: "shellConstructors.invalidDateExpectedIso8601",
                        defaultValue: "Invalid date \"\(s)\": expected ISO-8601 such as 2026-09-28T12:34:56.789Z"),
                    argument: 0)
            }
            return .date(ms)
        case .date(let ms):
            return .date(ms)
        case .int32(let i):
            return .date(Int64(i))
        case .int64(let i):
            return .date(i)
        case .double(let d) where d.isFinite && abs(d) < 9.2e18:
            return .date(Int64(d.rounded(.towardZero)))  // JS TimeClip truncates
        default:
            throw ShellConversionError(
                String(
                    localized: "shellConstructors.expectsAnIso8601String",
                    defaultValue: "\(name) expects an ISO-8601 string or milliseconds"), argument: 0)
        }
    }

    private func timestamp(_ args: [Argument]) throws(ShellConversionError) -> BSONValue {
        func part(_ value: BSONValue, _ argument: Int) throws(ShellConversionError) -> UInt32 {
            guard let v = Self.integer(value).flatMap({ UInt32(exactly: $0) }) else {
                throw ShellConversionError(
                    String(
                        localized: "shellConstructors.timestampValuesMustBeIntegers",
                        defaultValue: "Timestamp values must be integers between 0 and 4294967295"), argument: argument)
            }
            return v
        }
        switch args.count {
        case 0:
            return .timestamp(BSONTimestamp(t: 0, i: 0))
        case 1:
            guard case .document(let doc) = args[0].value, let t = doc["t"], let i = doc["i"], doc.count == 2 else {
                throw ShellConversionError(
                    String(
                        localized: "shellConstructors.timestampExpectsTIOr",
                        defaultValue: "Timestamp expects (t, i) or { t: …, i: … }"), argument: 0)
            }
            return .timestamp(BSONTimestamp(t: try part(t, 0), i: try part(i, 0)))
        case 2:
            return .timestamp(BSONTimestamp(t: try part(args[0].value, 0), i: try part(args[1].value, 1)))
        default:
            throw ShellConversionError(
                String(
                    localized: "shellConstructors.timestampExpectsTIOr",
                    defaultValue: "Timestamp expects (t, i) or { t: …, i: … }"))
        }
    }

    private func regex(_ name: String, _ args: [Argument]) throws(ShellConversionError) -> BSONValue {
        guard (1...2).contains(args.count) else {
            throw ShellConversionError(
                String(
                    localized: "shellConstructors.expectsAPatternAndFlags",
                    defaultValue: "\(name) expects a pattern and flags"))
        }
        var pattern: String
        var flags = ""
        switch args[0].value {
        case .string(let s): pattern = s
        case .regex(let r):
            pattern = r.pattern
            flags = r.options
        default:
            throw ShellConversionError(
                String(
                    localized: "shellConstructors.expectsAPatternString",
                    defaultValue: "\(name) expects a pattern string"), argument: 0)
        }
        if args.count == 2 {
            guard case .string(let f) = args[1].value else {
                throw ShellConversionError(
                    String(
                        localized: "shellConstructors.flagsMustBeAString",
                        defaultValue: "\(name) flags must be a string"), argument: 1)
            }
            flags = f
        }
        guard !pattern.utf8.contains(0), !flags.utf8.contains(0) else {
            throw ShellConversionError(
                String(
                    localized: "shellConstructors.regexContainsNul",
                    defaultValue: "Regular expressions can't contain the NUL character"))
        }
        do throws(ShellConversionError) {
            return .regex(BSONRegex(pattern: pattern, options: try Self.regexOptions(flags)))
        } catch {
            throw ShellConversionError(error.message, argument: args.count - 1)
        }
    }

    /// Flags MongoDB understands. JS-only flags (`g`, `y`, `d`, `v`) are rejected rather than mangled.
    static let regexFlags: Set<Character> = ["i", "m", "s", "x", "l", "u"]

    /// `flags` checked against what MongoDB supports and sorted, as BSON stores them (`/a/mi` is stored as "im").
    static func regexOptions(_ flags: String) throws(ShellConversionError) -> String {
        var seen: Set<Character> = []
        for flag in flags {
            guard regexFlags.contains(flag) else {
                throw ShellConversionError(
                    String(
                        localized: "shellParser.unsupportedRegexFlag",
                        defaultValue: "Unsupported regex flag '\(String(flag))'; MongoDB supports i, m, s, x, l and u"))
            }
            guard seen.insert(flag).inserted else {
                throw ShellConversionError(
                    String(
                        localized: "shellParser.duplicateRegexFlag",
                        defaultValue: "Duplicate regex flag '\(String(flag))'"))
            }
        }
        return String(flags.sorted())
    }

    // MARK: Extended JSON wrappers

    /// Converts a canonical or relaxed Extended JSON wrapper (`{ $oid: "…" }`, `{ $date: … }`, …) to its
    /// typed value. Returns nil for ordinary documents. `{ $regex, $options }` is deliberately left alone:
    /// in a filter it's the `$regex` query operator.
    static func extendedJSON(_ elements: [(String, BSONValue)]) throws(ShellConversionError) -> BSONValue? {
        guard let first = elements.first, first.0.hasPrefix("$"), elements.count <= 2 else { return nil }
        let keys = Set(elements.map(\.0))
        func value(_ key: String) -> BSONValue? { elements.first { $0.0 == key }?.1 }
        func string(_ key: String) throws(ShellConversionError) -> String {
            guard case .string(let s)? = value(key) else {
                throw ShellConversionError(
                    String(localized: "shellConstructors.expectsAString", defaultValue: "\(key) expects a string"))
            }
            return s
        }
        func document(_ key: String) throws(ShellConversionError) -> BSONDocument {
            guard case .document(let d)? = value(key) else {
                throw ShellConversionError(
                    String(localized: "shellConstructors.expectsADocument", defaultValue: "\(key) expects a document"))
            }
            return d
        }
        switch keys {
        case ["$oid"]:
            guard let id = ObjectId(hex: try string("$oid")) else {
                throw ShellConversionError(
                    String(
                        localized: "shellConstructors.invalidOidMustBe24",
                        defaultValue: "Invalid $oid: must be 24 hex characters"))
            }
            return .objectId(id)
        case ["$date"]:
            switch value("$date") {
            case .string(let s)?:
                guard let ms = ISODateParser.milliseconds(s) else {
                    throw ShellConversionError(
                        String(localized: "shellConstructors.invalidDate", defaultValue: "Invalid $date \"\(s)\""))
                }
                return .date(ms)
            case .int64(let ms)?: return .date(ms)
            case .int32(let ms)?: return .date(Int64(ms))
            default:
                throw ShellConversionError(
                    String(
                        localized: "shellConstructors.dateExpectsAnIso8601",
                        defaultValue: "$date expects an ISO-8601 string or { $numberLong: \"…\" }"))
            }
        case ["$numberInt"]:
            guard let v = Int32(try string("$numberInt")) else {
                throw ShellConversionError(
                    String(localized: "shellConstructors.invalidNumberInt", defaultValue: "Invalid $numberInt"))
            }
            return .int32(v)
        case ["$numberLong"]:
            guard let v = Int64(try string("$numberLong")) else {
                throw ShellConversionError(
                    String(localized: "shellConstructors.invalidNumberLong", defaultValue: "Invalid $numberLong"))
            }
            return .int64(v)
        case ["$numberDouble"]:
            guard let v = double(try string("$numberDouble")) else {
                throw ShellConversionError(
                    String(localized: "shellConstructors.invalidNumberDouble", defaultValue: "Invalid $numberDouble"))
            }
            return .double(v)
        case ["$numberDecimal"]:
            guard let v = Decimal128(try string("$numberDecimal")) else {
                throw ShellConversionError(
                    String(localized: "shellConstructors.invalidNumberDecimal", defaultValue: "Invalid $numberDecimal"))
            }
            return .decimal128(v)
        case ["$binary"]:
            let binary = try document("$binary")
            guard binary.count == 2, case .string(let b64)? = binary["base64"],
                case .string(let type)? = binary["subType"]
            else {
                throw ShellConversionError(
                    String(
                        localized: "shellConstructors.binaryExpectsBase64Subtype",
                        defaultValue: "$binary expects { base64: \"…\", subType: \"…\" }"))
            }
            return try binaryValue(base64: b64, subtype: type)
        case ["$binary", "$type"]:
            return try binaryValue(base64: try string("$binary"), subtype: try string("$type"))
        case ["$uuid"]:
            guard let bytes = uuid(try string("$uuid")) else {
                throw ShellConversionError(
                    String(localized: "shellConstructors.invalidUuid", defaultValue: "Invalid $uuid"))
            }
            return .binary(BSONBinary(subtype: BSONBinary.uuid, data: bytes))
        case ["$regularExpression"]:
            let regex = try document("$regularExpression")
            guard regex.count == 2, case .string(let pattern)? = regex["pattern"],
                case .string(let flags)? = regex["options"],
                !pattern.utf8.contains(0), !flags.utf8.contains(0)
            else {
                throw ShellConversionError(
                    String(
                        localized: "shellConstructors.regularExpressionWrapperExpects",
                        defaultValue: "$regularExpression expects { pattern: \"…\", options: \"…\" }"))
            }
            return .regex(BSONRegex(pattern: pattern, options: try regexOptions(flags)))
        case ["$timestamp"]:
            let ts = try document("$timestamp")
            guard ts.count == 2, let t = ts["t"].flatMap(integer).flatMap({ UInt32(exactly: $0) }),
                let i = ts["i"].flatMap(integer).flatMap({ UInt32(exactly: $0) })
            else {
                throw ShellConversionError(
                    String(
                        localized: "shellConstructors.timestampExpectsTIWith",
                        defaultValue: "$timestamp expects { t: …, i: … } with unsigned 32-bit integers"))
            }
            return .timestamp(BSONTimestamp(t: t, i: i))
        case ["$minKey"], ["$maxKey"]:
            guard value(first.0) == .int32(1) else {
                throw ShellConversionError(
                    String(localized: "shellConstructors.expectsOne", defaultValue: "\(first.0) expects 1"))
            }
            return first.0 == "$minKey" ? .minKey : .maxKey
        case ["$code"]:
            return .code(try string("$code"))
        case ["$code", "$scope"]:
            return .codeWithScope(code: try string("$code"), scope: try document("$scope"))
        case ["$symbol"]:
            return .symbol(try string("$symbol"))
        case ["$undefined"]:
            guard value("$undefined") == .bool(true) else {
                throw ShellConversionError(
                    String(localized: "shellConstructors.undefinedExpectsTrue", defaultValue: "$undefined expects true")
                )
            }
            return .undefined
        case ["$dbPointer"]:
            let pointer = try document("$dbPointer")
            guard pointer.count == 2, case .string(let ns)? = pointer["$ref"], case .objectId(let id)? = pointer["$id"]
            else {
                throw ShellConversionError(
                    String(
                        localized: "shellConstructors.dbpointerExpectsRefIdOid",
                        defaultValue: "$dbPointer expects { $ref: \"…\", $id: { $oid: \"…\" } }"))
            }
            return .dbPointer(namespace: ns, id: id)
        default:
            return nil
        }
    }

    private static func binaryValue(base64: String, subtype: String) throws(ShellConversionError) -> BSONValue {
        guard (1...2).contains(subtype.utf8.count), let type = UInt8(subtype, radix: 16) else {
            throw ShellConversionError(
                String(
                    localized: "shellConstructors.invalidBinarySubtype",
                    defaultValue: "Invalid binary subtype \"\(subtype)\": expected 1–2 hex digits"))
        }
        guard let data = Self.base64(base64) else {
            throw ShellConversionError(
                String(localized: "shellConstructors.invalidBase64Data", defaultValue: "Invalid base64 data"))
        }
        return .binary(BSONBinary(subtype: type, data: data))
    }

    // MARK: Conversions

    /// An exact integer from an int32, int64, integral double (within ±2⁵³) or integer string.
    static func integer(_ value: BSONValue) -> Int64? {
        switch value {
        case .int32(let i): Int64(i)
        case .int64(let i): i
        case .double(let d): abs(d) <= 9_007_199_254_740_992 ? Int64(exactly: d) : nil
        case .string(let s): Int64(s)
        default: nil
        }
    }

    /// A double from decimal text or `Infinity`/`-Infinity`/`NaN`. Hex floats and `inf` spellings are
    /// rejected even though `Double(_:)` accepts them.
    static func double(_ text: String) -> Double? {
        switch text {
        case "Infinity", "+Infinity": return .infinity
        case "-Infinity": return -.infinity
        case "NaN": return .nan
        default:
            let allowed = text.utf8.allSatisfy {
                ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2E || $0 | 0x20 == 0x65 || $0 == 0x2B || $0 == 0x2D
            }
            return allowed && text.utf8.contains(where: { $0 >= 0x30 && $0 <= 0x39 }) ? Double(text) : nil
        }
    }

    static func hex(_ text: String) -> [UInt8]? {
        let units = Array(text.utf16)
        guard units.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(units.count / 2)
        var index = 0
        while index < units.count {
            guard let high = ShellScanner.hexValue(units[index]), let low = ShellScanner.hexValue(units[index + 1])
            else {
                return nil
            }
            bytes.append(high << 4 | low)
            index += 2
        }
        return bytes
    }

    /// Standard base64; missing `=` padding is tolerated, anything else invalid is rejected.
    static func base64(_ text: String) -> [UInt8]? {
        var padded = text
        if padded.utf8.count % 4 != 0 { padded += String(repeating: "=", count: 4 - padded.utf8.count % 4) }
        return Data(base64Encoded: padded).map { Array($0) }
    }

    /// `8-4-4-4-12` hex groups or 32 plain hex digits.
    static func uuid(_ text: String) -> [UInt8]? {
        let groups = text.split(separator: "-", omittingEmptySubsequences: false).map(\.utf8.count)
        guard groups == [32] || groups == [8, 4, 4, 4, 12] else { return nil }
        return hex(text.replacing("-", with: ""))
    }
}

/// ISO-8601 parsing with exact milliseconds and no `Calendar`/`DateFormatter` (both round or depend on
/// locale). Accepts what mongosh's `ISODate` accepts: `2026-09-28`, `2026-09-28T12:34`, `…:56`, `…:56.789`
/// (extra fraction digits are truncated, like JS `Date`), `T`/`t`/space separators, `Z` or `±HH[:MM]`
/// offsets, basic format without dashes/colons, and ±6-digit extended years. No offset means UTC.
enum ISODateParser {
    static func milliseconds(_ text: String) -> Int64? {
        var parser = Cursor(units: Array(text.utf8))
        return parser.parse()
    }

    private struct Cursor {
        let units: [UInt8]
        var index = 0

        mutating func digits(_ count: Int) -> Int64? {
            guard index + count <= units.count else { return nil }
            var value: Int64 = 0
            for u in units[index..<index + count] {
                guard u >= 0x30, u <= 0x39 else { return nil }
                value = value * 10 + Int64(u - 0x30)
            }
            index += count
            return value
        }

        mutating func skip(_ u: UInt8) -> Bool {
            guard index < units.count, units[index] == u else { return false }
            index += 1
            return true
        }

        var atEnd: Bool { index == units.count }

        mutating func parse() -> Int64? {
            let year: Int64
            if index < units.count, units[index] == 0x2B || units[index] == 0x2D {
                let negative = units[index] == 0x2D
                index += 1
                guard let y = digits(6), !(negative && y == 0) else { return nil }
                year = negative ? -y : y
            } else {
                guard let y = digits(4) else { return nil }
                year = y
            }
            var month: Int64 = 1
            var day: Int64 = 1
            if !atEnd {
                let dashed = skip(0x2D)
                guard let m = digits(2) else { return nil }
                month = m
                if !atEnd, !dashed || units[index] == 0x2D {
                    _ = skip(0x2D)
                    guard let d = digits(2) else { return nil }
                    day = d
                }
            }
            guard (1...12).contains(month), (1...daysInMonth(year, month)).contains(day) else { return nil }
            var msOfDay: Int64 = 0
            var offsetMinutes: Int64 = 0
            if !atEnd {
                guard skip(0x54) || skip(0x74) || skip(0x20) else { return nil }
                guard let hour = digits(2), hour < 24 else { return nil }
                let colon = skip(0x3A)
                guard let minute = digits(2), minute < 60 else { return nil }
                var second: Int64 = 0
                var millis: Int64 = 0
                if index < units.count, colon ? units[index] == 0x3A : isDigit(units[index]) {
                    _ = skip(0x3A)
                    guard let s = digits(2), s < 60 else { return nil }
                    second = s
                    if skip(0x2E) || skip(0x2C) {
                        var scale: Int64 = 100
                        let start = index
                        while index < units.count, isDigit(units[index]) {
                            millis += Int64(units[index] - 0x30) * scale
                            scale /= 10
                            index += 1
                        }
                        guard index > start else { return nil }
                    }
                }
                msOfDay = ((hour * 60 + minute) * 60 + second) * 1000 + millis
                if skip(0x5A) || skip(0x7A) {
                    offsetMinutes = 0
                } else if index < units.count, units[index] == 0x2B || units[index] == 0x2D {
                    let sign: Int64 = units[index] == 0x2D ? -1 : 1
                    index += 1
                    guard let oh = digits(2), oh < 24 else { return nil }
                    var om: Int64 = 0
                    if !atEnd {
                        _ = skip(0x3A)
                        guard let m = digits(2), m < 60 else { return nil }
                        om = m
                    }
                    offsetMinutes = sign * (oh * 60 + om)
                }
            }
            guard atEnd else { return nil }
            return days(year, month, day) * 86_400_000 + msOfDay - offsetMinutes * 60_000
        }

        func isDigit(_ u: UInt8) -> Bool { u >= 0x30 && u <= 0x39 }

        func daysInMonth(_ year: Int64, _ month: Int64) -> Int64 {
            switch month {
            case 2: (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
            case 4, 6, 9, 11: 30
            default: 31
            }
        }

        /// Howard Hinnant's days-from-civil (proleptic Gregorian), the inverse of `ShellSyntax.civil`.
        func days(_ year: Int64, _ month: Int64, _ day: Int64) -> Int64 {
            let y = month <= 2 ? year - 1 : year
            let era = (y >= 0 ? y : y - 399) / 400
            let yoe = y - era * 400
            let mp = (month + 9) % 12
            let doy = (153 * mp + 2) / 5 + day - 1
            let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
            return era * 146_097 + doe - 719_468
        }
    }
}
