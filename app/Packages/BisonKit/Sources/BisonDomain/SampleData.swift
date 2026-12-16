import BSONCore
import Foundation

/// Deterministic sample documents for demo mode, previews and tests. Mirrors the QA seed data
/// (`.claude/skills/manual-qa/scripts/seed.js`) at a smaller scale.
public enum SampleData {
    public static let documents: [MongoNamespace: [BSONDocument]] = {
        let plans = ["free", "pro", "team", "enterprise"]
        let countries = ["US", "DE", "FR", "JP", "BR", "IN", "UA", "GB"]
        let statuses = ["new", "paid", "shipped", "failed", "refunded"]
        let epoch2024: Int64 = 1_704_067_200_000
        let epoch2026: Int64 = 1_767_225_600_000

        let users: [BSONDocument] = (0..<120).map { i in
            var fields: [(String, BSONValue)] = [
                ("_id", .objectId(objectID(1, i))),
                ("email", .string("user\(i)@example.com")),
                ("name", .string("User \(i)")),
                ("plan", .string(plans[i % plans.count])),
                ("country", .string(countries[i % countries.count])),
                ("createdAt", .date(epoch2024 + Int64(i) * 3_600_000)),
                (
                    "profile",
                    .document(["age": .int32(Int32(18 + i % 60)), "tags": .array(BSONDocument(array: ["a", "b"]))])
                ),
            ]
            if i % 10 == 0 { fields.append(("legacyField", "only on some docs")) }
            return (try? BSONDocument(fields)) ?? BSONDocument()
        }

        let orders: [BSONDocument] = (0..<240).map { i in
            let total = Decimal128("\(i % 500).\(String(format: "%02d", i % 100))") ?? Decimal128(low: 0, high: 0)
            let fields: [(String, BSONValue)] = [
                ("_id", .objectId(objectID(2, i))),
                ("userEmail", .string("user\(i % 120)@example.com")),
                ("status", .string(statuses[i % statuses.count])),
                ("total", .decimal128(total)),
                (
                    "items",
                    .array(
                        BSONDocument(
                            array: (0...(i % 3)).map {
                                .document(["sku": .string("SKU-\($0)"), "qty": .int32(Int32($0 + 1))])
                            }))
                ),
                ("createdAt", .date(epoch2026 + Int64(i) * 60_000)),
            ]
            return (try? BSONDocument(fields)) ?? BSONDocument()
        }

        let allTypes: BSONDocument = [
            "_id": .objectId(objectID(3, 1)),
            "string": "hello", "int32": .int32(42), "int64": .int64(9_007_199_254_740_993),
            "double": .double(3.141592653589793),
            "decimal": .decimal128(Decimal128("12345678901234567890.1234567890") ?? Decimal128(low: 0, high: 0)),
            "bool": true, "null": nil, "date": .date(1_790_000_000_789),
            "binary": .binary(BSONBinary(subtype: 4, data: Array(0..<16))),
            "regex": .regex(BSONRegex(pattern: "^ab+c$", options: "i")),
            "nested": .document(["level1": .document(["level2": "deep"])]),
            "array": .array(BSONDocument(array: [1, "two", 3.5, nil])),
        ]

        let metrics: [BSONDocument] = (0..<30).map { i in
            [
                "_id": .objectId(objectID(4, i)), "ts": .date(epoch2026 + Int64(i) * 60_000),
                "host": .string("web-\(i % 3)"), "cpu": .double(Double(i % 100) / 100),
            ]
        }

        return [
            MongoNamespace(database: "qa_shop", collection: "users"): users,
            MongoNamespace(database: "qa_shop", collection: "orders"): orders,
            MongoNamespace(database: "qa_shop", collection: "paid_orders"): orders.filter { $0["status"] == "paid" },
            MongoNamespace(database: "qa_shop", collection: "metrics"): metrics,
            MongoNamespace(database: "qa_types", collection: "all_types"): [allTypes],
        ]
    }()

    /// Collection names for the demo's `qa_many_tabs` database: short, long, dotted and non-Latin, to stress tabs.
    public static let manyTabsCollections: [String] = [
        "accounts", "addresses", "audit_log", "carts", "categories", "coupons", "customers", "deliveries",
        "events", "feature_flags", "invoices", "inventory", "logs", "notifications", "payments", "products",
        "refunds", "reviews", "sessions", "shipments", "subscriptions", "suppliers", "tickets", "warehouses",
        "a", "system.buckets.telemetry", "customer_lifetime_value_by_acquisition_channel_2026",
        "заказы", "注文履歴", "طلبات",
    ]

    /// `documents` plus a few rows in every `qa_many_tabs` collection.
    public static let demoDocuments: [MongoNamespace: [BSONDocument]] = {
        var all = documents
        for (index, name) in manyTabsCollections.enumerated() {
            let rows: [BSONDocument] = (0..<25).map { i in
                [
                    "_id": .objectId(objectID(UInt8(10 + index), i)), "name": .string("\(name) \(i)"),
                    "n": .int32(Int32(i)), "active": .bool(i % 3 != 0),
                ]
            }
            all[MongoNamespace(database: "qa_many_tabs", collection: name)] = rows
        }
        return all
    }()

    /// Deterministic ObjectIds: 4-byte timestamp, collection tag, index.
    static func objectID(_ tag: UInt8, _ index: Int) -> ObjectId {
        var bytes: [UInt8] = [0x65, 0x00, 0x00, 0x00, tag, 0, 0, 0, 0, 0, 0, 0]
        bytes[8] = UInt8(truncatingIfNeeded: index >> 24)
        bytes[9] = UInt8(truncatingIfNeeded: index >> 16)
        bytes[10] = UInt8(truncatingIfNeeded: index >> 8)
        bytes[11] = UInt8(truncatingIfNeeded: index)
        return ObjectId(bytes: bytes) ?? .generate()
    }
}
