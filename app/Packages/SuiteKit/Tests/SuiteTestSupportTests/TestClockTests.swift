import SuiteTestSupport
import Testing

@Test("sleep resumes only after time is advanced past the deadline")
func sleepWaitsForAdvance() async throws {
    let clock = TestClock()
    let task = Task { try await clock.sleep(for: .seconds(5)) }
    await clock.waitForSleepers()
    clock.advance(by: .seconds(4))
    #expect(clock.pendingSleepCount == 1)
    clock.advance(by: .seconds(1))
    try await task.value
    #expect(clock.pendingSleepCount == 0)
    #expect(clock.now.offset == .seconds(5))
}

@Test("a deadline already in the past returns immediately")
func pastDeadline() async throws {
    let clock = TestClock()
    clock.advance(by: .seconds(10))
    try await clock.sleep(until: clock.now.advanced(by: .seconds(-1)))
    #expect(clock.pendingSleepCount == 0)
}

@Test("sleepers wake in deadline order")
func wakeOrder() async throws {
    let clock = TestClock()
    let recorder = OrderRecorder()
    let late = Task {
        try await clock.sleep(for: .seconds(2))
        await recorder.append("late")
    }
    await clock.waitForSleepers(count: 1)
    let early = Task {
        try await clock.sleep(for: .seconds(1))
        await recorder.append("early")
    }
    await clock.waitForSleepers(count: 2)
    clock.advance(by: .seconds(1))
    try await early.value
    clock.advance(by: .seconds(1))
    try await late.value
    #expect(await recorder.values == ["early", "late"])
}

@Test("cancelling a sleeping task throws CancellationError and removes the sleeper")
func cancellationWhileSleeping() async {
    let clock = TestClock()
    let task = Task { try await clock.sleep(for: .seconds(60)) }
    await clock.waitForSleepers()
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(clock.pendingSleepCount == 0)
}

@Test("a task cancelled before sleeping throws immediately")
func cancelledBeforeSleeping() async {
    let clock = TestClock()
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        try await clock.sleep(for: .seconds(1))
    }
    await #expect(throws: CancellationError.self) { try await task.value }
}

@Test("instants compare and measure durations")
func instantArithmetic() {
    let a = TestClock.Instant(offset: .seconds(1))
    let b = a.advanced(by: .milliseconds(500))
    #expect(a < b)
    #expect(a.duration(to: b) == .milliseconds(500))
    #expect(TestClock().minimumResolution == .zero)
}

@Test("spec trait records requirement ids", .spec("M0-TEST"))
func specTrait() {
    let trait = SpecTrait.spec("TEST-1", "TEST-2")
    #expect(trait.requirementIDs == ["TEST-1", "TEST-2"])
    #expect(trait.isRecursive)
}

private actor OrderRecorder {
    private(set) var values: [String] = []
    func append(_ value: String) { values.append(value) }
}

@Test("integration tests are opt-in via SUITE_INTEGRATION, a name no app owns")
func integrationSwitch() {
    #expect(TestEnvironment.integrationVariable == "SUITE_INTEGRATION")
    #expect(TestEnvironment.integrationEnabled(["SUITE_INTEGRATION": "1"]))
    #expect(!TestEnvironment.integrationEnabled([:]))
    #expect(!TestEnvironment.integrationEnabled(["SUITE_INTEGRATION": "0"]))
    #expect(!TestEnvironment.integrationEnabled(["BISON_INTEGRATION": "1"]))
    let reason = ConditionTrait.integrationOnly.comments.map(\.rawValue).joined()
    #expect(reason.contains("SUITE_INTEGRATION=1"))
}
