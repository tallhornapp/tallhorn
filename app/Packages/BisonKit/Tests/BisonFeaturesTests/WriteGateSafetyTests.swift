import BSONCore
import BisonDomain
import BisonFeatures
import BisonTestSupport
import Testing

private let ns = MongoNamespace(database: "qa_shop", collection: "orders")

@MainActor
@Test(
    "a confirmation runs only the write it showed; a write that took its place is never run by it",
    .spec("EDT-05", "EDT-06"), .timeLimit(.minutes(3)))
func confirmRunsOnlyTheWriteShown() async {
    let gate = WriteGate(connection: ConnectionSafetyFlags())
    var ran: [String] = []
    await gate.request(.delete(ns, filter: ["_id": 1], multi: false)) { ran.append("first") }
    let shown = try? #require(gate.pending)
    await gate.request(.delete(ns, filter: ["status": "x"], multi: true), affectedCount: 9) { ran.append("second") }

    #expect(!(await gate.confirm(shown?.id)), "the sheet that showed the first write can't run the second")
    #expect(ran.isEmpty)
    #expect(gate.pending?.summary.affectedCount == 9)
    #expect(await gate.confirm(gate.pending?.id))
    #expect(ran == ["second"])
}

@MainActor
@Test(
    "a write waiting for confirmation is declined when another takes its place", .spec("QRY-10"),
    .timeLimit(.minutes(3)))
func replacedWriteIsDeclined() async throws {
    let gate = WriteGate(connection: ConnectionSafetyFlags())
    let waiting = Task { @MainActor in
        do throws(WriteDeclined) {
            try await gate.approve(.delete(ns, filter: ["_id": 1], multi: false))
            return "approved"
        } catch {
            return error.wasCancelled ? "declined" : "refused"
        }
    }
    try await waitUntil { gate.pending != nil }
    await gate.request(.delete(ns, filter: ["_id": 2], multi: false)) {}
    #expect(await waiting.value == "declined", "the script's write stops instead of waiting forever")
    gate.cancel()
}

@MainActor
@Test(
    "the confirmation carries the policy's warnings: an every-document filter and a TTL index",
    .spec("EDT-06", "IDX-02"), .timeLimit(.minutes(3)))
func confirmationsCarryWarnings() async {
    let gate = WriteGate(connection: ConnectionSafetyFlags())
    await gate.request(.update(ns, filter: [:], update: .document(["$set": ["a": 1]]), multi: true)) {}
    #expect(gate.pending?.summary.warnings.map(\.code) == [.emptyFilterWrite])
    gate.cancel()
    await gate.request(.createIndex(ns, keys: ["at": 1], options: ["expireAfterSeconds": 60])) {}
    #expect(gate.pending?.summary.warnings.map(\.code) == [.expiringIndex])
    #expect(gate.pending?.summary.isDestructive == true)
    gate.cancel()
}
