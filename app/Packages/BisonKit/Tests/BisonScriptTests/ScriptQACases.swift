import BSONCore
import BisonDomain
import Foundation

@testable import BisonScript

// Seed facts (app/.claude/skills/manual-qa/scripts/seed.js), used for every expectation below:
// users i = 0..<5000: plan = [free, pro, team, enterprise][i % 4], country = [US, DE, FR, JP, BR, IN, UA, GB][i % 8],
//   profile.age = 18 + i % 60, profile.tags = first (i % 4) of [a, b, c], legacyField when i % 10 == 0.
// orders i = 0..<100000: status = [new, paid, shipped, failed, refunded][i % 5], userEmail = user(i % 5000),
//   items = (i % 5) + 1 items { sku: SKU-k, qty: k + 1 }, total = (i % 50000) / 100, createdAt = 2026-01-01 + i min.
//   So user k's 20 orders all have status [k % 5], and an order's item count is its status index + 1.

enum QACases {
    static let all: [QACase] =
        language + reads + aggregations + types + edge + writes + errors + results + complex + habits + hostile
        + cursors + reviewFixes

    // MARK: JavaScript itself

    static let language: [QACase] = [
        QACase(
            name: "arithmetic, strings, arrays",
            script: #"print(1 + 2, "a".repeat(3), [1, 2, 3].map(x => x * 2).join(","))"#,
            check: Q.output(["3 aaa 2,4,6"])),
        QACase(
            name: "classes, closures, recursion",
            script: #"""
                class Counter { constructor() { this.n = 0 } inc() { return ++this.n } }
                const c = new Counter(); c.inc(); c.inc();
                const fib = n => n < 2 ? n : fib(n - 1) + fib(n - 2);
                const makeAdder = x => y => x + y;
                print(c.n, fib(20), makeAdder(40)(2));
                """#,
            check: Q.output(["2 6765 42"])),
        QACase(
            name: "destructuring, spread, template literals",
            script: #"""
                const { a, ...rest } = { a: 1, b: 2, c: 3 };
                const [first, , third = "d"] = ["x", "y"];
                print(`${a}-${Object.keys(rest).join("")}-${first}${third}`, Math.max(...[3, 9, 2]));
                """#,
            check: Q.output(["1-bc-xd 9"])),
        QACase(
            name: "Map, Set, generators, iterators",
            script: #"""
                function* gen() { yield 1; yield 2; yield 3 }
                const s = new Set([...gen(), 2, 3]);
                const m = new Map([["x", 1], ["y", 2]]);
                print(s.size, m.get("y"), [...gen()].reduce((a, b) => a + b), [...m.keys()].join(""));
                """#,
            check: Q.output(["3 2 6 xy"])),
        QACase(
            name: "try, catch, finally, custom errors",
            script: #"""
                class AppError extends Error { constructor(m) { super(m); this.name = "AppError" } }
                try { throw new AppError("boom") } catch (e) { print(e.name, e.message, e instanceof Error) } finally { print("finally") }
                """#,
            check: Q.output(["AppError boom true", "finally"])),
        QACase(
            name: "JSON and regular expressions",
            script:
                #"print(JSON.stringify({ a: [1, { b: 2 }] }), /b+c/.test("abbc"), "2026-09-28".replace(/-/g, "/"))"#,
            check: Q.output([#"{"a":[1,{"b":2}]} true 2026/09/28"#])),
        QACase(
            name: "promises resolve before the script finishes",
            script: #"Promise.resolve(41).then(v => print(v + 1)); print("sync")"#,
            check: Q.output(["sync", "42"])),
        QACase(
            name: "dates and Math",
            script: #"""
                const d = new Date(Date.UTC(2026, 0, 1));
                print(d.toISOString(), Math.round(2.5), Number.isInteger(4), (0.1 + 0.2).toFixed(2));
                """#,
            check: Q.output(["2026-01-01T00:00:00.000Z 3 true 0.30"])),
        QACase(
            name: "deep recursion on the script thread's stack",
            script: #"const depth = n => n === 0 ? 0 : 1 + depth(n - 1); print(depth(5000))"#,
            check: Q.output(["5000"])),
        QACase(
            name: "BigInt",
            script: #"print((2n ** 64n).toString())"#,
            check: Q.output(["18446744073709551616"])),
        QACase(
            name: "sleep waits",
            script: #"const t0 = Date.now(); sleep(120); print(Date.now() - t0 >= 100)"#,
            check: Q.output(["true"])),
        QACase(
            name: "thousands of print lines",
            script: #"for (let i = 0; i < 3000; i++) print(i)"#,
            check: Q.custom { run in
                run.output.count == 3000 && run.output.last == "2999" ? [] : ["got \(run.output.count) lines"]
            }),
        QACase(
            name: "console levels and printjson",
            script: #"""
                console.info("note"); console.warn("careful"); console.error("bad");
                console.log({ a: NumberLong("5") });
                printjson(db.users.findOne({ email: "user4@example.com" }, { _id: 0, email: 1, createdAt: 1 }));
                """#,
            check: Q.custom { run in
                var failures: [String] = []
                if run.warnings != ["careful"] { failures.append("warnings \(run.warnings)") }
                if run.errors != ["bad"] { failures.append("errors \(run.errors)") }
                if !run.info.contains("note") { failures.append("info lacks note") }
                if !(run.output.first?.contains(#"NumberLong("5")"#) ?? false) {
                    failures.append("NumberLong not shown")
                }
                if !(run.output.last?.contains(#"ISODate("2024-01-01T04:00:00.000Z")"#) ?? false) {
                    failures.append("date not shown as ISODate: \(run.output.last ?? "")")
                }
                return failures
            }),
    ]

    // MARK: Reads across collections and databases

    static let reads: [QACase] = [
        QACase(
            name: "count per distinct status",
            script: #"""
                const counts = {};
                for (const s of db.orders.distinct("status")) counts[s] = db.orders.countDocuments({ status: s });
                print(JSON.stringify(counts));
                """#,
            check: Q.output([#"{"failed":20000,"new":20000,"paid":20000,"refunded":20000,"shipped":20000}"#])),
        QACase(
            name: "join users to orders in JavaScript",
            script: #"""
                const u = db.users.findOne({ email: "user7@example.com" });
                const orders = db.orders.find({ userEmail: u.email }).toArray();
                print(u.plan, u.country, orders.length, [...new Set(orders.map(o => o.status))].join(","));
                """#,
            check: Q.output(["enterprise GB 20 shipped"])),
        QACase(
            name: "cursor chain: filter, projection, sort, skip, limit",
            script: #"""
                const docs = db.orders.find({ status: "paid" }, { _id: 0, userEmail: 1, createdAt: 1 })
                  .sort({ createdAt: -1 }).skip(2).limit(3).toArray();
                print(docs.length, Object.keys(docs[0]).sort().join(","), docs[0].userEmail);
                """#,
            check: Q.output(["3 createdAt,userEmail user4986@example.com"])),
        QACase(
            name: "hasNext/next loop, itcount, count",
            script: #"""
                const c = db.users.find({ country: "DE" }).sort({ email: 1 });
                let n = 0; while (c.hasNext()) { c.next(); n++; }
                print(n, db.users.find({ country: "DE" }).itcount(), db.users.find({ country: "DE" }).count());
                """#,
            check: Q.output(["625 625 625"])),
        QACase(
            name: "a cursor larger than one batch",
            script: #"print(db.orders.find({ status: "new" }, { _id: 1 }).toArray().length)"#,
            check: Q.output(["20000"])),
        QACase(
            name: "cursor map and spread",
            script: #"""
                print(db.users.find({}).sort({ email: 1 }).limit(3).map(u => u.email).join("|"));
                print([...db.users.find({ plan: "team" }).limit(5)].length);
                """#,
            check: Q.output(["user0@example.com|user1000@example.com|user1001@example.com", "5"])),
        QACase(
            name: "collation makes a query case-insensitive",
            script:
                #"print(db.users.find({ name: "user 5" }).collation({ locale: "en", strength: 2 }).toArray().length)"#,
            check: Q.output(["1"])),
        QACase(
            name: "JavaScript regex in a filter",
            script: #"print(db.users.countDocuments({ email: /^user99\d@/ }))"#,
            check: Q.output(["10"])),
        QACase(
            name: "$elemMatch, $size, $exists, $in",
            script: #"""
                print(db.orders.countDocuments({ items: { $elemMatch: { sku: "SKU-4", qty: 5 } } }));
                print(db.users.countDocuments({ "profile.tags": { $size: 3 } }));
                print(db.users.countDocuments({ legacyField: { $exists: true } }));
                print(db.users.countDocuments({ country: { $in: ["DE", "FR"] }, plan: "pro" }));
                """#,
            // DE and FR are i % 8 == 1 or 2; pro is i % 4 == 1: only i % 8 == 1 (odd, and 1 mod 4 → 1 or 5 mod 8).
            check: Q.output(["20000", "1250", "500", "625"])),
        QACase(
            name: "findOne misses return null",
            script: #"print(db.users.findOne({ email: "nobody" }))"#,
            check: Q.output(["null"])),
        QACase(
            name: "limit(0) means no limit; skipping past the end is empty",
            script: #"print(db.users.find({}).limit(0).itcount(), db.users.find({}).skip(10000).toArray().length)"#,
            check: Q.output(["5000 0"])),
        QACase(
            name: "estimatedDocumentCount, distinct with a filter",
            script:
                #"print(db.orders.estimatedDocumentCount(), db.orders.distinct("items.sku", { status: "new" }).join(","))"#,
            check: Q.output(["100000 SKU-0"])),
        QACase(
            name: "a view and a time-series collection",
            script: #"print(db.paid_orders.countDocuments({}), db.metrics.countDocuments({ host: "web-0" }))"#,
            check: Q.output(["20000 334"])),
        QACase(
            name: "four collections in three databases in one script",
            script: #"""
                const summary = {
                  users: db.users.estimatedDocumentCount(),
                  paid: db.paid_orders.countDocuments({}),
                  hosts: db.metrics.distinct("host").length,
                  typesDocs: db.getSiblingDB("qa_types").all_types.countDocuments({}),
                  edgeCollections: db.getSiblingDB("qa_edge").getCollectionNames().length,
                };
                print(JSON.stringify(summary));
                """#,
            check: Q.output([#"{"users":5000,"paid":20000,"hosts":3,"typesDocs":4,"edgeCollections":7}"#])),
        QACase(
            name: "collection names, stats, indexes, names",
            script: #"""
                const names = db.getCollectionNames();
                print(names.includes("orders"), names.includes("paid_orders"), names.some(n => n.startsWith("system.")));
                print(db.orders.stats().count, db.stats().objects > 0);
                print(db.users.getIndexes().map(i => i.name).sort().join(","));
                print(db.getName(), db.orders.getFullName(), db.getSiblingDB("qa_edge").capped.getName());
                print(db.getSiblingDB("qa_empty").getCollectionNames().join(","));
                """#,
            check: Q.output([
                "true true false", "100000 true", "_id_,email_1,plan_1_createdAt_-1", "qa_shop qa_shop.orders capped",
                "nothing_here",
            ])),
        QACase(
            name: "explain shows a collection scan on the unindexed field",
            script: #"""
                const p = db.orders.find({ userEmail: "user1@example.com" }).explain();
                print(JSON.stringify(p.queryPlanner.winningPlan).includes("COLLSCAN"));
                const q = db.orders.find({ status: "paid" }).sort({ createdAt: -1 }).limit(1).explain();
                print(JSON.stringify(q.queryPlanner.winningPlan).includes("IXSCAN"));
                """#,
            check: Q.output(["true", "true"])),
        QACase(
            name: "empty and missing collections",
            script: #"""
                const e = db.getSiblingDB("qa_empty").nothing_here;
                print(e.find({}).toArray().length, e.findOne(), db.no_such_collection.countDocuments({}));
                """#,
            check: Q.output(["0 null 0"])),
    ]

    // MARK: Aggregations

    static let aggregations: [QACase] = [
        QACase(
            name: "$lookup users to orders",
            script: #"""
                db.users.aggregate([
                  { $match: { email: { $in: ["user1@example.com", "user2@example.com"] } } },
                  { $lookup: { from: "orders", localField: "email", foreignField: "userEmail", as: "orders" } },
                  { $project: { _id: 0, email: 1, n: { $size: "$orders" }, statuses: { $setUnion: ["$orders.status"] } } },
                  { $sort: { email: 1 } }
                ]).forEach(x => print(x.email, x.n, x.statuses.join(",")));
                """#,
            check: Q.output(["user1@example.com 20 paid", "user2@example.com 20 shipped"])),
        QACase(
            name: "$group with $sum of $size",
            script: #"""
                db.orders.aggregate([
                  { $group: { _id: "$status", items: { $sum: { $size: "$items" } } } }, { $sort: { _id: 1 } }
                ]).forEach(g => print(g._id, g.items));
                """#,
            check: Q.output(["failed 80000", "new 20000", "paid 40000", "refunded 100000", "shipped 60000"])),
        QACase(
            name: "Decimal128 totals stay exact",
            script: #"""
                const t = db.orders.aggregate([{ $group: { _id: null, t: { $sum: "$total" } } }]).next().t;
                print(t.toString(), t instanceof NumberDecimal);
                """#,
            check: Q.custom { run in
                (run.output.first.map { $0.hasPrefix("24999500") && $0.hasSuffix(" true") } ?? false)
                    ? [] : ["decimal total \(run.output)"]
            }),
        QACase(
            name: "$facet with $sortByCount and $bucket",
            script: #"""
                const f = db.users.aggregate([{ $facet: {
                  byPlan: [{ $sortByCount: "$plan" }],
                  ages: [{ $bucket: { groupBy: "$profile.age", boundaries: [18, 30, 50, 78], default: "other" } }]
                } }]).next();
                print(f.byPlan.map(p => p._id + ":" + p.count).sort().join(" "));
                print(f.ages.map(b => b._id + ":" + b.count).join(" "));
                """#,
            check: Q.output(["enterprise:1250 free:1250 pro:1250 team:1250", "18:1008 30:1668 50:2324"])),
        QACase(
            name: "$unwind items and rank SKUs",
            script: #"""
                db.orders.aggregate([
                  { $unwind: "$items" },
                  { $group: { _id: "$items.sku", qty: { $sum: "$items.qty" } } },
                  { $sort: { qty: -1, _id: 1 } }, { $limit: 3 }
                ]).forEach(x => print(x._id, x.qty));
                """#,
            check: Q.output(["SKU-2 180000", "SKU-1 160000", "SKU-3 160000"])),
        QACase(
            name: "$setWindowFields running count",
            script: #"""
                const r = db.orders.aggregate([
                  { $match: { userEmail: "user0@example.com" } },
                  { $setWindowFields: { sortBy: { createdAt: 1 }, output: { running: { $sum: 1, window: { documents: ["unbounded", "current"] } } } } },
                  { $sort: { createdAt: -1 } }, { $limit: 1 }
                ]).next();
                print(r.running);
                """#,
            check: Q.output(["20"])),
        QACase(
            name: "$dateToString monthly buckets",
            script: #"""
                db.orders.aggregate([
                  { $group: { _id: { $dateToString: { format: "%Y-%m", date: "$createdAt" } }, n: { $sum: 1 } } },
                  { $sort: { _id: 1 } }, { $limit: 2 }
                ]).forEach(m => print(m._id, m.n));
                """#,
            check: Q.output(["2026-01 44640", "2026-02 40320"])),
        QACase(
            name: "aggregate options: allowDiskUse and a big $sort",
            script:
                #"print(db.orders.aggregate([{ $sort: { total: -1, _id: 1 } }, { $limit: 1 }], { allowDiskUse: true }).next().total.toString())"#,
            check: Q.output(["499.99"])),
    ]

    // MARK: BSON types through JavaScript

    static let types: [QACase] = [
        QACase(
            name: "every BSON type reads with its exact value",
            script: #"""
                const t = db.getSiblingDB("qa_types").all_types.findOne({ _id: ObjectId("650000000000000000000001") });
                print(t.int64.toString(), t.decimal.toString(), t.date.toISOString(), t.uuid.toString());
                print(t.regex.source, t.regex.flags, typeof t.int32, t.minKey instanceof MinKey, t.maxKey instanceof MaxKey);
                print(t.nested.level1.level2.level3.level4.deep, t.unicode, t.timestamp.t, t.timestamp.i, t.code.code);
                print(t.arrayMixed.length, typeof t.arrayMixed[2], JSON.stringify(t.emptyObject), t.emptyArray.length);
                print(t.dateNegative.toISOString(), t.dateEpoch.getTime(), t.nullValue, t.boolTrue);
                """#,
            check: Q.output([
                "9007199254740993 12345678901234567890.1234567890 2026-09-28T12:34:56.789Z 3b241101-e2bb-4255-8caf-4136c566a962",
                "^ab+c$ i number true true",
                "value Zürich — 東京 — 🦬 1727520000 7 function () { return 1; }",
                "7 number {} 0",
                "1901-01-01T00:00:00.000Z 0 null true",
            ])),
        QACase(
            name: "a document with every type round-trips through a write unchanged",
            script: #"""
                const src = db.getSiblingDB("qa_types").all_types.findOne({ _id: ObjectId("650000000000000000000001") });
                const scratch = db.getSiblingDB("qa_scratch").types_copy;
                scratch.deleteMany({});
                scratch.insertOne(src);
                const back = scratch.findOne({});
                print(back.int64.toString(), back.decimal.toString(), back.binary.base64, back.unicode === src.unicode);
                print(JSON.stringify(Object.keys(back)) === JSON.stringify(Object.keys(src)), back.arrayMixed[2] === 3);
                print(scratch.countDocuments({
                  int64: NumberLong("9007199254740993"), double: 3.141592653589793,
                  date: ISODate("2026-09-28T12:34:56.789Z"), timestamp: Timestamp({ t: 1727520000, i: 7 }),
                  decimal: NumberDecimal("12345678901234567890.1234567890"), uuid: UUID("3b241101-e2bb-4255-8caf-4136c566a962"),
                  "arrayMixed.2": 3, "nested.level1.level2.level3.level4.deep": "value"
                }));
                """#,
            check: Q.output([
                "9007199254740993 12345678901234567890.1234567890 SGVsbG8gQmlzb24= true", "true true", "1",
            ])),
        QACase(
            name: "string, int and compound _id lookups",
            script: #"""
                const t = db.getSiblingDB("qa_types").all_types;
                print(t.findOne({ _id: "string-id" }).note, "|", t.findOne({ _id: 12345 }).note, "|", t.findOne({ _id: { compound: 1, key: "x" } }).note);
                """#,
            check: Q.output([
                "document with a string _id | document with an int _id | document with an object _id"
            ])),
        QACase(
            name: "Timestamp and numeric equality across Int32, Int64 and Double",
            script: #"""
                print(db.getSiblingDB("qa_types").all_types.countDocuments({ timestamp: Timestamp({ t: 1727520000, i: 7 }) }));
                print(db.getSiblingDB("qa_edge").heterogeneous.countDocuments({ value: 1 }));
                print(db.getSiblingDB("qa_edge").heterogeneous.countDocuments({ value: NumberLong("1") }));
                """#,
            check: Q.output(["1", "2", "2"])),
        QACase(
            name: "Int64 beyond 2^53 keeps its digits (arithmetic falls back to Number, as in mongosh)",
            script:
                #"const n = NumberLong("9007199254740993"); print(n.toString(), n + 0, n.toNumber() === 9007199254740992)"#,
            check: Q.output(["9007199254740993 9007199254740992 true"])),
        QACase(
            name: "plain numbers print as JavaScript writes them",
            script: #"print(3000000000, 1.5, -0, 2 ** 53, NaN, Infinity, true, null, undefined)"#,
            check: Q.output(["3000000000 1.5 0 9007199254740992 NaN Infinity true null undefined"])),
        QACase(
            name: "whole-number doubles, Int32 and Int64 keep their BSON types through a write",
            script: #"""
                const c = db.getSiblingDB("qa_scratch").numbers;
                c.deleteMany({});
                c.insertOne({ d: Double(5), i: 5, l: NumberLong("5"), big: 3000000000, frac: 2.5 });
                const types = c.aggregate([{ $project: { _id: 0, d: { $type: "$d" }, i: { $type: "$i" }, l: { $type: "$l" }, big: { $type: "$big" }, frac: { $type: "$frac" } } }]).next();
                print(JSON.stringify(types));
                """#,
            check: Q.output([#"{"d":"double","i":"int","l":"long","big":"double","frac":"double"}"#])),
        QACase(
            name: "new ObjectIds are valid and compare by value",
            script:
                #"const a = ObjectId(); print(a.toString().length, a.equals(ObjectId(a.toHexString())), /^[0-9a-f]{24}$/.test(a.toHexString()))"#,
            check: Q.output(["24 true true"])),
        QACase(
            name: "dates from the database are JavaScript Dates",
            script: #"""
                const first = db.orders.find({}).sort({ createdAt: 1 }).limit(1).next();
                print(first.createdAt instanceof Date, first.createdAt.getUTCFullYear(), first.total instanceof NumberDecimal);
                """#,
            check: Q.output(["true 2026 true"])),
        QACase(
            name: "heterogeneous values print as JSON with their types",
            script:
                #"db.getSiblingDB("qa_edge").heterogeneous.find({}, { _id: 0 }).forEach(d => print(JSON.stringify(d)))"#,
            check: Q.output([
                #"{"value":1}"#, #"{"value":"1"}"#, #"{"value":1.5}"#, #"{"value":{"$numberLong":"1"}}"#,
                #"{"value":null}"#, #"{"other":true}"#,
            ])),
    ]

    // MARK: Edge data

    static let edge: [QACase] = [
        QACase(
            name: "weird keys: empty, dotted, $-prefixed, unicode, very long",
            script: #"""
                const w = db.getSiblingDB("qa_edge").weird_keys.findOne({}, { _id: 0 });
                print(Object.keys(w).length, w["with.dot"], "|", w["$dollar"], "|", w[""], "|", w["ünïcödé"], w["k".repeat(200)]);
                """#,
            check: Q.output(["6 dotted key | dollar-prefixed key | empty key | 2 very long key"])),
        QACase(
            name: "a 10 MB document",
            script: #"const b = db.getSiblingDB("qa_edge").big_doc.findOne({ _id: "big" }); print(b.blob.length)"#,
            check: Q.output(["10485760"])),
        QACase(
            name: "a 50,000-element array",
            script:
                #"const a = db.getSiblingDB("qa_edge").big_array.findOne(); print(a.values.length, a.values.reduce((s, x) => s + x, 0))"#,
            check: Q.output(["50000 1249975000"])),
        QACase(
            name: "a 500-field document",
            script: #"print(Object.keys(db.getSiblingDB("qa_edge").wide_doc.findOne({}, { _id: 0 })).length)"#,
            check: Q.output(["500"])),
        QACase(
            name: "a capped collection's stats",
            script: #"print(db.getSiblingDB("qa_edge").capped.stats().count >= 0)"#,
            check: Q.output(["true"])),
    ]

    // MARK: Writes (qa_scratch), each confirmed

    static let writes: [QACase] = [
        QACase(
            name: "insert, update, replace, delete in one script",
            script: #"""
                const c = db.getSiblingDB("qa_scratch").crud;
                c.deleteMany({});
                const ins = c.insertMany([{ k: 1, tags: [] }, { k: 2, tags: [] }, { k: 3, tags: [] }]);
                print(Object.keys(ins.insertedIds).length);
                const up = c.updateMany({ k: { $gte: 2 } }, { $inc: { k: 10 }, $push: { tags: "x" } });
                print(up.matchedCount, up.modifiedCount);
                print(c.replaceOne({ k: 1 }, { k: 100, replaced: true }).modifiedCount);
                const del = c.deleteOne({ k: 12 });
                print(del.deletedCount, c.countDocuments({}), c.find({}, { _id: 0, k: 1 }).sort({ k: 1 }).toArray().map(d => d.k).join(","));
                """#,
            check: Q.custom { run in
                var failures: [String] = []
                if run.output != ["3", "2 2", "1", "1 2 13,100"] { failures.append("output \(run.output)") }
                if run.confirmed.count != 5 { failures.append("\(run.confirmed.count) confirmations, expected 5") }
                return failures
            }),
        QACase(
            name: "create and drop an index",
            script: #"""
                const c = db.getSiblingDB("qa_scratch").idx;
                c.deleteMany({}); c.insertOne({ a: 1 });
                print(c.createIndex({ a: 1, b: -1 }, { name: "a_b" }), c.getIndexes().length);
                c.dropIndex("a_b");
                print(c.getIndexes().length);
                """#,
            check: Q.output(["a_b 2", "1"])),
        QACase(
            name: "$out runs once, after confirmation",
            script: #"""
                db.orders.aggregate([{ $match: { status: "refunded" } }, { $limit: 50 }, { $out: { db: "qa_scratch", coll: "refunded_sample" } }]);
                print(db.getSiblingDB("qa_scratch").refunded_sample.countDocuments({}));
                """#,
            check: Q.custom { run in
                var failures: [String] = []
                if run.output != ["50"] { failures.append("output \(run.output)") }
                if run.confirmed.count != 1 { failures.append("\(run.confirmed.count) confirmations") }
                return failures
            }),
        QACase(
            name: "$merge into another database",
            script: #"""
                db.users.aggregate([
                  { $group: { _id: "$plan", n: { $sum: 1 } } },
                  { $merge: { into: { db: "qa_scratch", coll: "plan_counts" }, whenMatched: "replace" } }
                ]);
                print(db.getSiblingDB("qa_scratch").plan_counts.find({}).sort({ _id: 1 }).toArray().map(d => d._id + "=" + d.n).join(" "));
                """#,
            check: Q.output(["enterprise=1250 free=1250 pro=1250 team=1250"])),
        QACase(
            name: "ETL: read, compute in JavaScript, write",
            script: #"""
                const target = db.getSiblingDB("qa_scratch").user_summary;
                target.deleteMany({});
                const docs = db.users.find({ country: "JP" }).limit(40).toArray()
                  .map(u => ({ email: u.email, orders: db.orders.countDocuments({ userEmail: u.email }), at: new Date(0) }));
                target.insertMany(docs);
                print(target.countDocuments({ orders: 20 }), target.findOne({}).at.getTime());
                """#,
            check: Q.output(["40 0"])),
        QACase(
            name: "functions and undefined are left out of stored documents",
            script: #"""
                const x = db.getSiblingDB("qa_scratch").fn;
                x.deleteMany({});
                x.insertOne({ a: 1, f: () => 1, u: undefined, n: null });
                print(JSON.stringify(Object.keys(x.findOne({}, { _id: 0 }))));
                """#,
            check: Q.output([#"["a","n"]"#])),
        QACase(
            name: "a declined write stops the script",
            script: #"print("a"); db.getSiblingDB("qa_scratch").x.insertOne({ a: 1 }); print("b")"#,
            check: Q.all(
                Q.error(containing: "Refused by QA", line: 1), { run in run.output == ["a"] ? [] : ["\(run.output)"] }),
            refuseWrites: true),
    ]

    // MARK: Errors

    static let errors: [QACase] = [
        QACase(
            name: "syntax error",
            script: #"db.users.find({ plan: "pro" )"#,
            check: Q.error(containing: "SyntaxError")),
        QACase(
            name: "a TypeError inside a callback points at its line",
            script: #"""
                db.users.find({}).limit(2).forEach(u => {
                  u.profile.missing.deep = 1;
                });
                """#,
            check: Q.error(containing: "TypeError", line: 2)),
        QACase(
            name: "a server error surfaces with the server's reason",
            script: #"db.users.find({ $foo: 1 }).toArray()"#,
            check: Q.error(containing: "$foo", line: 1)),
        QACase(
            name: "the validator rejects a document",
            script: #"""
                const v = db.getSiblingDB("qa_edge").validated;
                v.insertOne({ nope: 1 });
                """#,
            check: Q.error(containing: "validation", line: 2)),
        QACase(
            name: "duplicate key",
            script: #"db.users.insertOne({ email: "user0@example.com" })"#,
            check: Q.error(containing: "duplicate key")),
        QACase(
            name: "writing to a view fails",
            script: #"db.paid_orders.insertOne({ a: 1 })"#,
            check: Q.error(containing: "view")),
        QACase(
            name: "an invalid ObjectId",
            script: #"db.users.findOne({ _id: ObjectId("xyz") })"#,
            check: Q.error(containing: "ObjectId")),
        QACase(
            name: "a cursor can't be stored",
            script: #"db.getSiblingDB("qa_scratch").x.insertOne({ c: db.users.find() })"#,
            check: Q.error(containing: "cursor")),
        QACase(
            name: "drop, runCommand, update pipelines and upserts explain themselves",
            script: #"db.getSiblingDB("qa_scratch").crud.drop()"#,
            check: Q.error(containing: "can't drop")),
        QACase(
            name: "runCommand is refused",
            script: #"db.runCommand({ ping: 1 })"#,
            check: Q.error(containing: "raw commands")),
        QACase(
            name: "update pipelines are refused",
            script: #"db.getSiblingDB("qa_scratch").crud.updateOne({}, [{ $set: { a: 1 } }])"#,
            check: Q.error(containing: "pipelines")),
        QACase(
            name: "upserts are refused",
            script: #"db.getSiblingDB("qa_scratch").crud.updateOne({ z: 1 }, { $set: { a: 1 } }, { upsert: true })"#,
            check: Q.error(containing: "Upserts")),
        QACase(
            name: "arrayFilters are refused before anything is sent",
            script: #"""
                const c = db.getSiblingDB("qa_scratch").af;
                c.deleteMany({}); c.insertOne({ tags: ["x"] });
                c.updateOne({}, { $set: { "tags.$[t]": "y" } }, { arrayFilters: [{ t: "x" }] });
                """#,
            check: Q.error(containing: "arrayFilters option isn't supported")),
        QACase(
            name: "maxTimeMS stops a slow query",
            script: #"db.orders.find({ $where: "sleep(5); return true" }).maxTimeMS(100).toArray()"#,
            check: Q.error(containing: "too long")),
    ]

    // MARK: What the Results tab gets

    static let results: [QACase] = [
        QACase(
            name: "a trailing cursor becomes the Results query",
            script: #"const s = "failed"; db.orders.find({ status: s }).sort({ createdAt: -1 }).limit(7)"#,
            check: Q.custom { run in
                guard case .query(.find(let collection, let parts), let namespace)? = run.result else {
                    return ["result \(String(describing: run.result))"]
                }
                var failures: [String] = []
                if collection != "orders" || namespace.database != "qa_shop" {
                    failures.append("namespace \(namespace)")
                }
                if parts.filter != ["status": "failed"] || parts.limit != 7 || parts.sort != ["createdAt": -1] {
                    failures.append("parts \(parts)")
                }
                return failures
            }),
        QACase(
            name: "a trailing aggregation becomes the Results query",
            script: #"db.orders.aggregate([{ $group: { _id: "$status", n: { $sum: 1 } } }])"#,
            check: Q.custom { run in
                if case .query(.aggregate(_, let pipeline), _)? = run.result, pipeline.count == 1 { return [] }
                return ["result \(String(describing: run.result))"]
            }),
        QACase(
            name: "a trailing value becomes the result",
            script: #"db.users.findOne({ email: "user3@example.com" }, { _id: 0, plan: 1 })"#,
            check: Q.value(.document(["plan": "enterprise"]))),
        QACase(
            name: "a trailing count becomes the result",
            script: #"db.orders.countDocuments({ status: "paid" })"#,
            check: Q.value(.int32(20_000))),
        QACase(
            name: "the last query wins when the script ends with a print",
            script: #"db.orders.find({ status: "new" }).limit(2).toArray(); print("done")"#,
            check: Q.custom { run in
                if case .query(.find(_, let parts), _)? = run.result, parts.limit == 2 { return [] }
                return ["result \(String(describing: run.result))"]
            }),
        QACase(
            name: "a write pipeline isn't re-run as the Results query",
            script:
                #"db.orders.aggregate([{ $match: { status: "new" } }, { $limit: 1 }, { $out: { db: "qa_scratch", coll: "one" } }])"#,
            check: Q.custom { run in
                run.result == ScriptResult.none ? [] : ["result \(String(describing: run.result))"]
            }),
    ]

    // MARK: Long scripts that combine everything

    static let complex: [QACase] = [
        QACase(
            name: "a report: several collections, JavaScript math, a write, and reading it back",
            script: #"""
                // Revenue per plan: join in JavaScript, aggregate on the server, store the report, read it back.
                const planOf = new Map();
                db.users.find({}, { _id: 0, email: 1, plan: 1 }).forEach(u => planOf.set(u.email, u.plan));
                const perUser = db.orders.aggregate([
                  { $match: { status: { $in: ["paid", "shipped"] } } },
                  { $group: { _id: "$userEmail", orders: { $sum: 1 }, items: { $sum: { $size: "$items" } } } }
                ]).toArray();
                const byPlan = {};
                for (const row of perUser) {
                  const plan = planOf.get(row._id);
                  byPlan[plan] = byPlan[plan] || { plan, users: 0, orders: 0, items: 0 };
                  byPlan[plan].users += 1; byPlan[plan].orders += row.orders; byPlan[plan].items += row.items;
                }
                const report = db.getSiblingDB("qa_scratch").plan_report;
                report.deleteMany({});
                report.insertMany(Object.values(byPlan).map(r => ({ ...r, at: ISODate("2026-09-29T00:00:00Z") })));
                report.find({}, { _id: 0, at: 0 }).sort({ plan: 1 }).forEach(r => print(r.plan, r.users, r.orders, r.items));
                print(report.countDocuments({ at: ISODate("2026-09-29T00:00:00Z") }));
                """#,
            // paid users are k % 5 == 1, shipped k % 5 == 2: 2000 users, 20 orders each; paid orders have 2 items, shipped 3.
            // Plans are k % 4. Users with k % 5 in {1, 2}: per plan 500 (k % 20 classes spread evenly).
            check: Q.custom { run in
                guard run.output.count == 5 else { return ["output \(run.output)"] }
                let rows = run.output.prefix(4).map { $0.split(separator: " ").map(String.init) }
                var failures: [String] = []
                if rows.map(\.[0]) != ["enterprise", "free", "pro", "team"] { failures.append("plans \(rows)") }
                if rows.map(\.[1]).reduce(0, { $0 + Int($1)! }) != 2000 { failures.append("users \(rows)") }
                if rows.map(\.[2]).reduce(0, { $0 + Int($1)! }) != 40000 { failures.append("orders \(rows)") }
                if rows.map(\.[3]).reduce(0, { $0 + Int($1)! }) != 100000 { failures.append("items \(rows)") }
                if run.output.last != "4" { failures.append("stored \(run.output.last ?? "")") }
                return failures
            }),
        QACase(
            name: "nested cursors: a cursor opened inside another cursor's loop",
            script: #"""
                const lines = [];
                db.users.find({ country: "UA" }).sort({ email: 1 }).limit(3).forEach(u => {
                  const statuses = db.orders.find({ userEmail: u.email }, { status: 1 }).limit(2).map(o => o.status);
                  const inner = db.orders.find({ userEmail: u.email });
                  const firstTwo = [inner.next().status, inner.next().status];
                  lines.push(`${u.email}:${statuses.join("/")}:${firstTwo.join("/")}`);
                });
                lines.forEach(l => print(l));
                """#,
            // UA is k % 8 == 6; byte order puts user1006, user1014, user1022 first; status [k % 5]: paid, refunded, shipped.
            check: Q.output([
                "user1006@example.com:paid/paid:paid/paid", "user1014@example.com:refunded/refunded:refunded/refunded",
                "user1022@example.com:shipped/shipped:shipped/shipped",
            ])),
        QACase(
            name: "$lookup with a sub-pipeline and let, $unionWith, $replaceRoot",
            script: #"""
                const r = db.users.aggregate([
                  { $match: { email: "user3@example.com" } },
                  { $lookup: {
                      from: "orders", let: { e: "$email" },
                      pipeline: [{ $match: { $expr: { $eq: ["$userEmail", "$$e"] } } }, { $sort: { createdAt: -1 } }, { $limit: 2 }, { $project: { _id: 0, status: 1 } }],
                      as: "recent" } },
                  { $replaceRoot: { newRoot: { email: "$email", recent: "$recent.status" } } },
                  { $unionWith: { coll: "metrics", pipeline: [{ $group: { _id: null, n: { $sum: 1 } } }, { $project: { _id: 0, email: "metrics", recent: ["$n"] } }] } }
                ]).toArray();
                r.forEach(x => print(x.email, JSON.stringify(x.recent)));
                """#,
            check: Q.output([#"user3@example.com ["failed","failed"]"#, "metrics [1000]"])),
        QACase(
            name: "$graphLookup over data built in the script",
            script: #"""
                const g = db.getSiblingDB("qa_scratch").org;
                g.deleteMany({});
                g.insertMany([{ _id: "ceo" }, { _id: "cto", boss: "ceo" }, { _id: "dev1", boss: "cto" }, { _id: "dev2", boss: "cto" }, { _id: "intern", boss: "dev1" }]);
                const chain = g.aggregate([
                  { $match: { _id: "intern" } },
                  { $graphLookup: { from: "org", startWith: "$boss", connectFromField: "boss", connectToField: "_id", as: "chain", depthField: "d" } },
                  { $project: { chain: { $map: { input: { $sortArray: { input: "$chain", sortBy: { d: 1 } } }, in: "$$this._id" } } } }
                ]).next().chain;
                print(chain.join(" → "));
                """#,
            check: Q.output(["dev1 → cto → ceo"])),
        QACase(
            name: "expression operators: $cond, $switch, $map, $filter, $reduce, $let",
            script: #"""
                const o = db.orders.aggregate([
                  { $match: { status: "refunded" } }, { $limit: 1 },
                  { $project: { _id: 0,
                      big: { $cond: [{ $gte: [{ $size: "$items" }, 5] }, "big", "small"] },
                      kind: { $switch: { branches: [{ case: { $eq: ["$status", "refunded"] }, then: "R" }], default: "?" } },
                      skus: { $map: { input: "$items", in: "$$this.sku" } },
                      heavy: { $size: { $filter: { input: "$items", cond: { $gte: ["$$this.qty", 3] } } } },
                      qty: { $reduce: { input: "$items", initialValue: 0, in: { $add: ["$$value", "$$this.qty"] } } },
                      twice: { $let: { vars: { n: { $size: "$items" } }, in: { $multiply: ["$$n", 2] } } } } }
                ]).next();
                print(o.big, o.kind, o.skus.join(","), o.heavy, o.qty, o.twice);
                """#,
            check: Q.output(["big R SKU-0,SKU-1,SKU-2,SKU-3,SKU-4 3 15 10"])),
        QACase(
            name: "a bulk insert of 5,000 generated documents, then aggregate them",
            script: #"""
                const c = db.getSiblingDB("qa_scratch").bulk;
                c.deleteMany({});
                const docs = Array.from({ length: 5000 }, (_, i) => ({ i, even: i % 2 === 0, bucket: "b" + (i % 7), at: new Date(Date.UTC(2026, 0, 1) + i * 1000) }));
                c.insertMany(docs);
                const r = c.aggregate([{ $group: { _id: "$even", n: { $sum: 1 }, sum: { $sum: "$i" } } }, { $sort: { _id: 1 } }]).toArray();
                print(c.countDocuments({}), r.map(x => `${x._id}:${x.n}:${x.sum}`).join(" "), c.distinct("bucket").length);
                """#,
            check: Q.output(["5000 false:2500:6250000 true:2500:6247500 7"])),
        QACase(
            name: "updates with $set on nested paths, $unset, $rename, $addToSet, $pull, $min, $mul",
            script: #"""
                const c = db.getSiblingDB("qa_scratch").ops;
                c.deleteMany({});
                c.insertOne({ _id: 1, a: { b: 1 }, tags: ["x", "y"], n: 10, old: true });
                c.updateOne({ _id: 1 }, { $set: { "a.c": 2 }, $unset: { old: "" }, $rename: { n: "count" }, $addToSet: { tags: "z" } });
                c.updateOne({ _id: 1 }, { $pull: { tags: "x" }, $min: { count: 3 }, $mul: { "a.b": 7 } });
                const d = c.findOne({ _id: 1 });
                print(JSON.stringify(d.a), d.tags.join(","), d.count, "old" in d);
                """#,
            check: Q.output([#"{"b":7,"c":2} y,z 3 false"#])),
        QACase(
            name: "update results when nothing matches, and deleteMany counts",
            script: #"""
                const c = db.getSiblingDB("qa_scratch").counts;
                c.deleteMany({});
                c.insertMany([{ g: 1 }, { g: 1 }, { g: 2 }]);
                const u = c.updateMany({ g: 99 }, { $set: { x: 1 } });
                const d = c.deleteMany({ g: 1 });
                print(u.matchedCount, u.modifiedCount, d.deletedCount, c.countDocuments({}));
                """#,
            check: Q.output(["0 0 2 1"])),
        QACase(
            name: "dates: queries with JavaScript Dates and ISODate, date math",
            script: #"""
                const feb = new Date("2026-02-01T00:00:00Z");
                const before = db.orders.countDocuments({ createdAt: { $lt: feb } });
                const between = db.orders.countDocuments({ createdAt: { $gte: ISODate("2026-01-01T00:00:00Z"), $lt: ISODate("2026-01-02T00:00:00Z") } });
                const last = db.orders.find({}).sort({ createdAt: -1 }).limit(1).next().createdAt;
                print(before, between, Math.round((last - feb) / 86400000));
                """#,
            // January = 44,640 minutes; a day = 1,440; the last order is 99,999 min after Jan 1 → day 69.44 → 38 days after Feb 1.
            check: Q.output(["44640 1440 38"])),
        QACase(
            name: "a long script with many small functions",
            script: (1...60).map { "function f\($0)(x) { return x + \($0) }" }.joined(separator: "\n")
                + "\nprint([" + (1...60).map { "f\($0)(0)" }.joined(separator: ", ") + "].reduce((a, b) => a + b))",
            check: Q.output(["1830"])),
    ]

    // MARK: mongosh habits

    static let habits: [QACase] = [
        QACase(
            name: "pretty(), forEach(printjson), getCollection, bracket access",
            script: #"""
                db.users.find({ email: "user8@example.com" }, { _id: 0, plan: 1 }).pretty().forEach(printjson);
                print(db.getCollection("paid_orders").countDocuments({}), db["orders"].countDocuments({ status: "new" }));
                """#,
            check: Q.custom { run in
                run.output.count == 2 && run.output[0].contains(#"plan: "free""#) && run.output[1] == "20000 20000"
                    ? [] : ["output \(run.output)"]
            }),
        QACase(
            name: "ObjectId timestamps and sub-collection names",
            script: #"""
                const id = ObjectId("650000000000000000000001");
                print(id.getTimestamp().toISOString(), db.system.profile.getFullName(), db.getCollection("a.b").getName());
                print(db.orders);
                """#,
            check: Q.output(["2023-09-12T06:06:56.000Z qa_shop.system.profile a.b", "qa_shop.orders"])),
        QACase(
            name: "hint() explains that it isn't supported",
            script: #"db.orders.find({}).hint({ status: 1 }).toArray()"#,
            check: Q.error(containing: "hint() isn't supported")),
        QACase(
            name: "each run starts fresh: globals don't leak between runs",
            script: #"print(typeof leakedFromEarlierRun)"#,
            check: Q.output(["undefined"])),
        QACase(
            name: "a variable named like a collection doesn't break db",
            script:
                #"const orders = db.orders; const users = db.getCollection("users"); print(orders.countDocuments({ status: "paid" }), users.countDocuments({ plan: "pro" }))"#,
            check: Q.output(["20000 1250"])),
    ]

    // MARK: Hostile or malformed input

    static let hostile: [QACase] = [
        QACase(
            name: "insertMany of nothing",
            script: #"db.getSiblingDB("qa_scratch").x.insertMany([])"#,
            check: Q.error(containing: "at least one document")),
        QACase(
            name: "a document nested deeper than BSON allows",
            script: #"""
                let deep = {}; let cur = deep;
                for (let i = 0; i < 150; i++) { cur.n = {}; cur = cur.n; }
                db.getSiblingDB("qa_scratch").x.insertOne(deep);
                """#,
            check: Q.error(containing: "deep")),
        QACase(
            name: "a thrown string, number and object",
            script: #"throw "plain string""#,
            check: Q.error(containing: "plain string")),
        QACase(
            name: "throwing a number",
            script: #"throw 42"#,
            check: Q.error(containing: "42")),
        QACase(
            name: "prototype pollution attempts stay inside the script",
            script: #"""
                Object.prototype.polluted = "yes";
                const d = db.users.findOne({ email: "user9@example.com" }, { _id: 0, plan: 1 });
                print(JSON.stringify(d), Object.keys(d).length);
                """#,
            check: Q.custom { run in
                run.output.first?.hasPrefix(#"{"plan":"pro"}"#) == true ? [] : ["output \(run.output)"]
            }),
        QACase(
            name: "keys that look like operators are passed through to the server's own checks",
            script: #"db.getSiblingDB("qa_scratch").x.find({ "$where": 1 }).toArray()"#,
            check: Q.error(containing: "$where")),
        QACase(
            name: "a 5 MB string survives a write and read",
            script: #"""
                const c = db.getSiblingDB("qa_scratch").bigstring;
                c.deleteMany({});
                c.insertOne({ _id: 1, s: "é".repeat(2_500_000) });
                print(c.findOne({ _id: 1 }).s.length);
                """#,
            check: Q.output(["2500000"])),
        QACase(
            name: "unicode, emoji and control characters in strings and keys",
            script: #"""
                const c = db.getSiblingDB("qa_scratch").uni;
                c.deleteMany({});
                c.insertOne({ _id: 1, "ключ": "значение", emoji: "🦬🧪", ctl: "tab\there\nline", quote: "a \"q\" \\ b" });
                const d = c.findOne({ _id: 1 });
                print(d["ключ"], d.emoji, JSON.stringify(d.ctl), JSON.stringify(d.quote));
                """#,
            check: Q.output([#"значение 🦬🧪 "tab\there\nline" "a \"q\" \\ b""#])),
    ]

    // MARK: Cursor mechanics (regressions for batch paging)

    static let cursors: [QACase] = [
        QACase(
            name: "a $group larger than one batch returns every row exactly once",
            script: #"""
                const rows = db.orders.aggregate([{ $group: { _id: "$userEmail", n: { $sum: 1 } } }]).toArray();
                const unique = new Set(rows.map(r => r._id));
                print(rows.length, unique.size, rows.reduce((s, r) => s + r.n, 0));
                """#,
            check: Q.output(["5000 5000 100000"])),
        QACase(
            name: "an unsorted scan of 100,000 documents sees each one once",
            script: #"""
                const ids = new Set(); let n = 0;
                db.orders.find({}, { _id: 1 }).forEach(d => { ids.add(d._id.toHexString()); n++; });
                print(n, ids.size);
                """#,
            check: Q.output(["100000 100000"])),
        QACase(
            name: "an abandoned cursor doesn't block later queries",
            script: #"""
                const c = db.orders.find({});
                c.next(); c.next();
                print(db.users.countDocuments({}), db.orders.find({ status: "new" }).limit(3).toArray().length);
                """#,
            check: Q.output(["5000 3"])),
        QACase(
            name: "thirty cursors open at the same time",
            script: #"""
                const cursors = Array.from({ length: 30 }, (_, i) => db.orders.find({ userEmail: `user${i}@example.com` }).sort({ createdAt: 1 }));
                const firsts = cursors.map(c => c.next().userEmail);
                const seconds = cursors.map(c => c.next().userEmail);
                print(firsts.length, firsts.every((e, i) => e === seconds[i]), cursors.reduce((s, c) => s + c.itcount(), 0));
                """#,
            // Each user has 20 orders; after two next() calls, 18 remain per cursor.
            check: Q.output(["30 true 540"])),
        QACase(
            name: "skip and limit on an aggregation cursor",
            script:
                #"print(db.orders.aggregate([{ $match: { status: "paid" } }, { $sort: { createdAt: 1 } }]).skip(19998).limit(5).toArray().length)"#,
            check: Q.output(["2"])),
        QACase(
            name: "a cursor can't be changed after it starts",
            script: #"const c = db.users.find({}); c.next(); c.sort({ email: 1 })"#,
            check: Q.error(containing: "already started")),
        QACase(
            name: "next() past the end explains itself",
            script: #"const c = db.users.find({ email: "user1@example.com" }); c.next(); c.next()"#,
            check: Q.error(containing: "no more documents")),
    ]

    // MARK: Regressions from the code and security reviews

    static let reviewFixes: [QACase] = [
        QACase(
            name: "extreme limit and skip values clamp instead of crashing",
            script: #"""
                print(db.users.find({}).limit(NumberLong("-9223372036854775808")).itcount(),
                      db.users.find({}).skip(NumberLong("9223372036854775807")).itcount(),
                      db.users.find({}).limit(-3).itcount());
                """#,
            check: Q.output(["5000 0 3"])),
        QACase(
            name: "a date without an offset is UTC, in values and in queries",
            script: #"""
                const local = ISODate("2026-01-01T00:00:00"), utc = ISODate("2026-01-01T00:00:00Z");
                const range = (from, to) => db.orders.countDocuments({ createdAt: { $gte: from, $lt: to } });
                print(local.getTime() === utc.getTime(),
                      range(ISODate("2026-01-01T00:00:00"), ISODate("2026-01-02T00:00:00"))
                        === range(ISODate("2026-01-01T00:00:00Z"), ISODate("2026-01-02T00:00:00Z")));
                """#,
            check: Q.output(["true true"])),
        QACase(
            name: "__proto__ keys and awkward regexes survive a trip through the server",
            script: #"""
                const c = db.getSiblingDB("qa_scratch").awkward;
                c.deleteMany({});
                const doc = { ["__proto__"]: { polluted: 1 }, re: /a\/b"'\d+/im, constructor: 2 };
                c.insertOne(doc);
                const back = c.findOne({}, { _id: 0 });
                print(Object.keys(back).join(","), ({}).polluted === undefined, back.re.source, back.re.flags);
                c.insertOne(back);
                print(c.countDocuments({ re: /a\/b"'\d+/im }));
                """#,
            check: Q.output([#"__proto__,re,constructor true a\/b"'\d+ im"#, "2"])),
        QACase(
            name: "write options Tallhorn can't honour are refused, not ignored",
            script: #"""
                const c = db.getSiblingDB("qa_scratch").opts;
                const tries = [
                  () => c.updateOne({ a: 1 }, { $set: { b: 1 } }, { upsert: true }),
                  () => c.updateMany({ a: 1 }, { $set: { b: 1 } }, { writeConcern: { w: 0 } }),
                  () => c.deleteMany({ a: 1 }, { collation: { locale: "en" } }),
                  () => c.replaceOne({ a: 1 }, { b: 1 }, { hint: { a: 1 } }),
                ];
                for (const t of tries) { try { t(); print("ran"); } catch (e) { print(e.message.split(" ").slice(0, 3).join(" ")); } }
                print(c.updateOne({ a: 1 }, { $set: { b: 1 } }, { upsert: false }).matchedCount);
                """#,
            check: Q.output([
                "Upserts aren't supported", "The writeConcern option", "The collation option", "The hint option", "0",
            ])),
        QACase(
            name: "dropIndex(\"*\") is confirmed as dropping every index",
            script: #"""
                const c = db.getSiblingDB("qa_scratch").indexed;
                c.deleteMany({}); c.insertOne({ a: 1, b: 2 });
                c.createIndex({ a: 1 }); c.createIndex({ b: -1 }, { name: "b_desc" });
                print(c.getIndexes().length);
                c.dropIndex("*");
                print(c.getIndexes().map(i => i.name).join(","));
                """#,
            check: Q.all(
                Q.output(["3", "_id_"]),
                { run in
                    run.confirmed.contains { if case .dropIndex(_, "*") = $0 { true } else { false } }
                        ? [] : ["dropIndex(\"*\") wasn't confirmed as such: \(run.confirmed)"]
                })),
        QACase(
            name: "a TTL index is created after confirmation with its expiry",
            script: #"""
                const c = db.getSiblingDB("qa_scratch").ttl;
                c.deleteMany({}); c.insertOne({ at: new Date() });
                c.createIndex({ at: 1 }, { expireAfterSeconds: 3600 });
                print(c.getIndexes().find(i => i.name === "at_1").expireAfterSeconds);
                """#,
            check: Q.all(
                Q.output(["3600"]),
                { run in
                    run.confirmed.contains {
                        if case .createIndex(_, _, let options?) = $0 {
                            options["expireAfterSeconds"] != nil
                        } else {
                            false
                        }
                    } ? [] : ["the TTL createIndex wasn't confirmed with its options"]
                })),
        QACase(
            name: "explain() after $out doesn't run the write a second time",
            script: #"""
                const src = db.getSiblingDB("qa_scratch").src;
                src.deleteMany({}); src.insertMany([{ n: 1 }, { n: 2 }]);
                const cursor = src.aggregate([{ $out: "dst" }]);
                print(db.getSiblingDB("qa_scratch").dst.countDocuments({}));
                cursor.explain();
                """#,
            check: { run in
                var failures = Q.error(containing: "would run the write")(run)
                if run.output != ["2"] { failures.append("output \(run.output) ≠ [2]") }
                let outs = run.confirmed.filter { if case .aggregate = $0 { true } else { false } }
                if outs.count != 1 { failures.append("$out confirmed \(outs.count) times") }
                return failures
            }),
        QACase(
            name: "a closed cursor is empty and later cursors still work",
            script: #"""
                const c = db.orders.find({});
                c.next(); c.close();
                print(c.hasNext(), db.orders.find({ status: "paid" }).limit(2).itcount());
                """#,
            check: Q.output(["false 2"])),
        QACase(
            name: "unknown cursor options are refused, not silently dropped",
            script: #"db.orders.aggregate([{ $match: {} }], { hint: { status: 1 } }).toArray()"#,
            check: Q.error(containing: "hint option isn't supported")),
        QACase(
            name: "an update without operators and a replacement with them are refused; nothing changes",
            script: #"""
                const c = db.getSiblingDB("qa_scratch").noop;
                c.deleteMany({}); c.insertOne({ _id: 1, a: 1, b: 2 });
                try { c.updateOne({ _id: 1 }, { a: 5 }); } catch (e) { print(e.message.split(":")[0]); }
                try { c.replaceOne({ _id: 1 }, { $set: { a: 5 } }); } catch (e) { print(e.message.split(":")[0]); }
                print(JSON.stringify(c.findOne({ _id: 1 })));
                """#,
            check: Q.all(
                Q.output([
                    "This update would replace the whole document", "A replacement can't contain update operators",
                    #"{"_id":1,"a":1,"b":2}"#,
                ]),
                { run in run.confirmed.count == 2 ? [] : ["\(run.confirmed.count) confirmations, expected 2"] })),
        QACase(
            name: "a declined write stops the script even when the script catches it",
            script: #"""
                for (const i of [1, 2, 3]) { try { db.getSiblingDB("qa_scratch").x.insertOne({ i }); } catch (e) { print("caught"); } }
                print("after");
                """#,
            check: Q.all(
                Q.error(containing: "Refused by QA", line: 1), { run in run.output.isEmpty ? [] : ["\(run.output)"] }),
            refuseWrites: true),
        QACase(
            name: "find options and read collations reach the server",
            script: #"""
                const c = { locale: "en", strength: 2 };
                print(db.users.countDocuments({ name: "USER 5" }), db.users.countDocuments({ name: "USER 5" }, { collation: c }));
                print(db.users.find({ name: "USER 5" }, { _id: 0, email: 1 }, { collation: c }).toArray().map(u => u.email).join(","));
                print(db.users.distinct("plan", { plan: "PRO" }, { collation: c }).join(","));
                print(db.users.find({}, { _id: 0, email: 1 }, { sort: { email: 1 }, skip: 1, limit: 2 }).toArray().map(u => u.email).join(","));
                """#,
            check: Q.output(["0 1", "user5@example.com", "pro", "user1000@example.com,user1001@example.com"])),
        QACase(
            name: "options Tallhorn can't honour are refused for reads and inserts",
            script: #"""
                const tries = [
                  () => db.users.find({}, {}, { hint: { email: 1 } }).toArray(),
                  () => db.users.countDocuments({}, { limit: 1 }),
                  () => db.users.distinct("plan", {}, { readConcern: { level: "local" } }),
                  () => db.getSiblingDB("qa_scratch").x.insertMany([{ a: 1 }], { ordered: false }),
                ];
                for (const t of tries) { try { t(); print("ran"); } catch (e) { print(e.message.split(" ").slice(0, 3).join(" ")); } }
                """#,
            check: Q.output([
                "The hint option", "The limit option", "The readConcern option", "Unordered inserts aren't",
            ])),
        QACase(
            name: "ISODate and Date read text like single statements",
            script: #"""
                print(ISODate("2026-01-01 00:00:00").toISOString(), ISODate("2026-01-01t00:00:00").getTime() === ISODate("2026-01-01T00:00:00Z").getTime());
                print(Date("2026-01-01") instanceof Date, db.orders.countDocuments({ createdAt: { $lt: ISODate("2026-01-01 00:01:00") } }));
                """#,
            check: Q.output(["2026-01-01T00:00:00.000Z true", "true 1"])),
        QACase(
            name: "key order and whole-number doubles survive a read and a write",
            script: #"""
                const c = db.getSiblingDB("qa_scratch").shape;
                c.deleteMany({}); c.insertOne({ _id: 0 });
                // $out keeps the order $arrayToObject builds ($merge would apply the fields in sorted order).
                c.aggregate([{ $replaceWith: { $arrayToObject: [[["_id", 1], ["b", 1], ["10", Double(2)], ["a", Double(0)], ["2", "two"]]] } },
                  { $out: "shape_src" }]);
                const d = db.getSiblingDB("qa_scratch").shape_src.findOne({ _id: 1 });
                print(d.a instanceof Double, d["10"] + 1, d["10"].toFixed(1), Number(d.a) === 0);
                c.insertOne({ ...d, _id: 2 });
                const back = c.aggregate([{ $match: { _id: 2 } }, { $project: {
                  keys: { $map: { input: { $objectToArray: "$$ROOT" }, in: "$$this.k" } }, ten: { $type: "$10" }, a: { $type: "$a" } } }]).next();
                print(back.keys.join(","), back.ten, back.a);
                """#,
            check: Q.output(["true 3 2.0 true", "_id,b,10,a,2 double double"])),
        QACase(
            name: "an error in async code fails the run with its line",
            script: #"""
                async function main() {
                  await null;
                  db.users.findOne({ $bad: 1 });
                }
                main()
                """#,
            check: Q.error(containing: "$bad", line: 3)),
        QACase(
            name: "a long mixed script: read, aggregate across databases, write, read back, clean up",
            script: #"""
                const scratch = db.getSiblingDB("qa_scratch");
                scratch.summary.deleteMany({});
                const plans = db.users.distinct("plan").sort();
                for (const plan of plans) {
                  const emails = db.users.find({ plan }, { email: 1, _id: 0 }).toArray().map(u => u.email);
                  const [agg] = db.orders.aggregate([
                    { $match: { userEmail: { $in: emails.slice(0, 50) } } },
                    { $group: { _id: null, orders: { $sum: 1 }, statuses: { $addToSet: "$status" } } },
                  ]).toArray();
                  scratch.summary.insertOne({ plan, users: emails.length, orders: agg ? agg.orders : 0,
                                              statuses: agg ? agg.statuses.length : 0, at: ISODate("2026-09-29T00:00:00") });
                }
                const back = scratch.summary.find({}, { _id: 0 }).sort({ plan: 1 }).toArray();
                print(back.length === plans.length, back.every(r => r.at.toISOString() === "2026-09-29T00:00:00.000Z"),
                      back.reduce((s, r) => s + r.users, 0));
                scratch.summary.deleteMany({});
                print(scratch.summary.countDocuments({}));
                """#,
            check: Q.output(["true true 5000", "0"])),
    ]
}
