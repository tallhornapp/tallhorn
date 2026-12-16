import BSONCore
import Foundation
import Testing

@testable import BisonDomain

private func list(_ values: BSONValue...) -> BSONValue { .array(BSONDocument(array: values)) }

private let day: Int64 = 86_400_000
/// 2026-01-15T10:30:00Z (a Thursday).
private let jan15: Int64 = 1_768_473_000_000

private let groupRows: [BSONDocument] = [
    ["s": "paid", "n": 2, "t": .date(jan15), "tags": list("a", "b")],
    ["s": "paid", "n": .int64(3), "t": .date(jan15 + 40 * day), "tags": list()],
    ["s": "new", "n": 5.5, "t": .date(jan15 + 100 * day)],
    ["s": "new", "t": .date(jan15 + 101 * day), "tags": list("c")],
]

@Test("the demo engine groups with the common accumulators, in first-seen order")
func inMemoryGroup() {
    let result = InMemoryQuery.run(
        [
            [
                "$group": [
                    "_id": "$s", "count": ["$sum": 1], "total": ["$sum": "$n"], "avg": ["$avg": "$n"],
                    "min": ["$min": "$n"], "max": ["$max": "$n"], "c": ["$count": .document([:])],
                    "first": ["$first": "$n"],
                    "last": ["$last": "$s"], "all": ["$push": "$n"], "set": ["$addToSet": "$s"], "x": ["$nope": 1],
                ]
            ],
            ["$sort": ["count": -1, "_id": 1]],
        ], on: groupRows)
    #expect(result.map { $0["_id"] } == ["new", "paid"])
    let paid = result[1]
    #expect(paid["count"] == .int32(2) && paid["total"] == .int64(5) && paid["avg"] == .double(2.5))
    #expect(paid["min"] == 2 && paid["max"] == .int64(3) && paid["c"] == .int32(2) && paid["first"] == 2)
    #expect(paid["last"] == "paid" && paid["set"] == list("paid") && paid["x"] == .null)
    #expect(result[0]["total"] == .double(5.5) && result[0]["all"] == list(5.5))
}

@Test("dates truncate to periods and split into parts, in UTC")
func inMemoryDates() {
    func key(_ expression: BSONValue) -> [BSONValue?] {
        InMemoryQuery.run([["$group": ["_id": expression]]], on: groupRows).map { $0["_id"] }
    }
    #expect(key(["$dateTrunc": ["date": "$t", "unit": "month"]]).count == 3)  // Jan, Feb, Apr
    #expect(key(["$dateTrunc": ["date": "$t", "unit": "quarter"]]).count == 2)
    #expect(key(["$dateTrunc": ["date": "$t", "unit": "year"]]).count == 1)
    #expect(key(["$dateTrunc": ["date": "$t", "unit": "week"]]).count == 3)
    #expect(key(["$dateTrunc": ["date": "$t", "unit": "day"]]).count == 4)
    let hour = InMemoryExpression.evaluate(["$dateTrunc": ["date": "$t", "unit": "hour"]], in: groupRows[0])
    #expect(hour == .date(jan15 - 30 * 60_000))
    #expect(
        InMemoryExpression.evaluate(["$dateTrunc": ["date": "$t", "unit": "minute"]], in: groupRows[0]) == .date(jan15))
    #expect(InMemoryExpression.evaluate(["$dateTrunc": ["date": "$t", "unit": "era"]], in: groupRows[0]) == nil)
    #expect(InMemoryExpression.evaluate(["$dateTrunc": ["date": "$s", "unit": "day"]], in: groupRows[0]) == nil)
    #expect(InMemoryExpression.evaluate(["$year": "$t"], in: groupRows[0]) == .int32(2026))
    #expect(InMemoryExpression.evaluate(["$month": ["date": "$t"]], in: groupRows[0]) == .int32(1))
    #expect(InMemoryExpression.evaluate(["$dayOfMonth": "$t"], in: groupRows[0]) == .int32(15))
    #expect(InMemoryExpression.evaluate(["$dayOfWeek": "$t"], in: groupRows[0]) == .int32(5))  // Thursday
    #expect(InMemoryExpression.evaluate(["$hour": "$t"], in: groupRows[0]) == .int32(10))
    #expect(InMemoryExpression.evaluate(["$isoWeek": "$t"], in: groupRows[0]) == .int32(3))
    #expect(InMemoryExpression.evaluate(["$hour": "$s"], in: groupRows[0]) == nil)
}

@Test("numbers bin, arrays unwind and measure, and conditions pick values")
func inMemoryExpressions() {
    let bin: BSONValue = ["$multiply": list(["$floor": ["$divide": list("$n", 2)]], 2)]
    #expect(InMemoryExpression.evaluate(bin, in: groupRows[2]) == .double(4))
    #expect(InMemoryExpression.evaluate(["$divide": list("$n", 0)], in: groupRows[0]) == nil)
    #expect(InMemoryExpression.evaluate(["$add": list("$n", 1)], in: groupRows[0]) == .double(3))
    #expect(InMemoryExpression.evaluate(["$subtract": list("$n", 1)], in: groupRows[0]) == .double(1))
    #expect(InMemoryExpression.evaluate(["$add": list("$missing", 1)], in: groupRows[0]) == nil)
    #expect(InMemoryExpression.evaluate(["$size": "$tags"], in: groupRows[0]) == .int32(2))
    #expect(InMemoryExpression.evaluate(["$size": "$s"], in: groupRows[0]) == nil)
    #expect(InMemoryExpression.evaluate(["$arrayElemAt": list("$tags", -1)], in: groupRows[0]) == "b")
    #expect(InMemoryExpression.evaluate(["$arrayElemAt": list("$tags", 5)], in: groupRows[0]) == nil)
    #expect(InMemoryExpression.evaluate(["$ifNull": list("$missing", "none")], in: groupRows[0]) == "none")
    #expect(InMemoryExpression.evaluate(["$cond": list(["$eq": list("$s", "paid")], 1, 0)], in: groupRows[0]) == 1)
    #expect(InMemoryExpression.evaluate(["$cond": list(["$eq": list("$s", "paid")], 1, 0)], in: groupRows[2]) == 0)
    #expect(InMemoryExpression.evaluate(["$toString": "$n"], in: groupRows[0]) == "2")
    #expect(InMemoryExpression.evaluate(["$literal": "$s"], in: groupRows[0]) == "$s")
    #expect(InMemoryExpression.evaluate("$$ROOT", in: groupRows[0]) == .document(groupRows[0]))
    #expect(InMemoryExpression.evaluate("$$NOW", in: groupRows[0]) == nil)
    #expect(InMemoryExpression.evaluate(["a": "$s", "b": 1], in: groupRows[0]) == .document(["a": "paid", "b": 1]))
    #expect(InMemoryExpression.evaluate(["$nope": 1], in: groupRows[0]) == nil)

    let unwound = InMemoryQuery.run([["$unwind": "$tags"]], on: groupRows)
    #expect(unwound.compactMap { $0["tags"] } == ["a", "b", "c"])
    let kept = InMemoryQuery.run([["$unwind": ["path": "$tags", "preserveNullAndEmptyArrays": true]]], on: groupRows)
    #expect(kept.count == 5)
    #expect(InMemoryQuery.run([["$unwind": "$s"]], on: groupRows).count == 4)  // scalars pass as themselves
    #expect(InMemoryQuery.run([["$unwind": "tags"]], on: groupRows).count == 4)  // not a path: unchanged
    #expect(InMemoryQuery.run([["$unwind": 1]], on: groupRows).count == 4)
}
