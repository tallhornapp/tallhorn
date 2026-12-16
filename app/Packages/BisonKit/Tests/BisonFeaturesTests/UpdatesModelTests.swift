import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteTestSupport
import SuiteUpdates
import Testing

// What Check for Updates… finds, and what the strip that answers it does (AC7 and AC9 of
// the spec of UPD-01…03). The question and the daily checks are in `UpdatesScheduleTests`. Nothing here
// asks tallhorn.app, opens a browser or leaves a preference file.

/// A model that isn't started: no question, no daily checks.
private func model(
    _ client: any LatestReleaseClient, running: String = "1.3.0", macOS: String = "27.2",
    open: @escaping (URL) -> Void = { Issue.record("a browser was opened at \($0)") }
) throws -> UpdatesModel {
    UpdatesModel(
        client: client, currentVersion: try version(running), systemVersion: try version(macOS),
        defaults: InMemoryDefaults(), now: { Date(timeIntervalSince1970: 1_800_000_000) }, clock: TestClock(),
        open: open)
}

@Test("until the menu command is chosen, nothing is asked and nothing is said", .spec("UPD-01", "UPD-02"))
func nothingBeforeTheCommand() async throws {
    let client = FakeLatestReleaseClient([try found("1.4.0")])
    let updates = try model(client)
    // Turns enough for a check that starts by itself to have asked and been answered.
    for _ in 1...100 { await Task.yield() }
    #expect(updates.notice == nil)
    #expect(!updates.isChecking)
    #expect(client.callCount == 0)
}

// MARK: - What a check finds

@Test(
    "a menu check that finds 1.4.0 names 1.4.0", .spec("UPD-01"),
    // It runs on this Mac: the file doesn't say what it needs, or names an older macOS or exactly this one.
    arguments: [nil, "15.0", "27.2", "27.2.0"] as [String?])
func findsNewerVersion(minimumMacOS: String?) async throws {
    let client = FakeLatestReleaseClient([try found("1.4.0", needing: minimumMacOS)])
    let updates = try model(client)
    await updates.checkNow()
    #expect(updates.notice == .available(try version("1.4.0")))
    #expect(updates.currentVersion.description == "1.3.0")
    #expect(client.callCount == 1)
}

@Test(
    "a menu check that finds 1.3.0 or 1.2.9 says this is the newest", .spec("UPD-01"),
    // What an older version needs doesn't matter.
    arguments: [("1.3.0", nil), ("1.3", nil), ("1.2.9", nil), ("1.3.0", "99.0"), ("1.2.9", "99.0")]
        as [(String, String?)])
func findsNothingNewer(published: String, minimumMacOS: String?) async throws {
    let updates = try model(FakeLatestReleaseClient([try found(published, needing: minimumMacOS)]))
    await updates.checkNow()
    #expect(updates.notice == .newest)
}

@Test("a menu check compares versions by number, not by text", .spec("UPD-01"))
func comparesByNumber() async throws {
    let old = try model(FakeLatestReleaseClient([try found("1.10.0")]), running: "1.9.9")
    await old.checkNow()
    #expect(old.notice == .available(try version("1.10.0")))

    let new = try model(FakeLatestReleaseClient([try found("1.9.9")]), running: "1.10.0")
    await new.checkNow()
    #expect(new.notice == .newest)
}

@Test(
    "a menu check that finds a version needing a newer macOS names both", .spec("UPD-01"),
    arguments: [("27.2", "28.0"), ("27.2", "27.2.1"), ("27.9", "27.10")])
func findsVersionForNewerSystem(macOS: String, minimum: String) async throws {
    let updates = try model(FakeLatestReleaseClient([try found("2.0.0", needing: minimum)]), macOS: macOS)
    await updates.checkNow()
    #expect(updates.notice == .needsNewerSystem(try version("2.0.0"), minimum: try version(minimum)))
}

@Test(
    "a menu check that fails says it couldn't check, whatever the reason", .spec("UPD-01"),
    arguments: [
        .insecureAddress, .unreachable, .timedOut, .status(204), .status(404), .status(500), .tooManyForwards,
        .tooLarge, .invalid,
    ] as [UpdateCheckError])
func failureIsSaid(error: UpdateCheckError) async throws {
    let updates = try model(FakeLatestReleaseClient([.failure(error)]))
    await updates.checkNow()
    #expect(updates.notice == .failed)
    #expect(!updates.isChecking)
}

@Test("each check's answer takes the place of the one before, a failure's too", .spec("UPD-01"))
func answersReplaceEachOther() async throws {
    let client = FakeLatestReleaseClient([
        try found("1.4.0"), .failure(.timedOut), try found("2.0.0", needing: "28.0"), try found("1.3.0"),
        try found("1.4.1"),
    ])
    let updates = try model(client)
    var said: [UpdatesModel.Notice?] = []
    for _ in 1...5 {
        await updates.checkNow()
        said.append(updates.notice)
    }
    let expected: [UpdatesModel.Notice?] = [
        .available(try version("1.4.0")), .failed,
        .needsNewerSystem(try version("2.0.0"), minimum: try version("28.0")),
        .newest, .available(try version("1.4.1")),
    ]
    #expect(said == expected)
    #expect(client.callCount == 5)
}

// MARK: - The strip's buttons

@Test("Download opens exactly https://tallhorn.app/download and closes the strip", .spec("UPD-01"))
func downloadOpensThePage() async throws {
    var opened: [String] = []
    let client = FakeLatestReleaseClient([try found("1.4.0")])
    let updates = try model(client) { opened.append($0.absoluteString) }
    await updates.checkNow()
    #expect(opened == [])  // finding a version opens nothing by itself

    updates.download()
    #expect(opened == ["https://tallhorn.app/download"])
    #expect(updates.notice == nil)
    #expect(client.callCount == 1)
}

@Test(
    "after Later or Download, the menu command shows the version again", .spec("UPD-01"),
    arguments: ["Later", "Download…"])
func menuShowsTheVersionAgain(closedWith button: String) async throws {
    let client = FakeLatestReleaseClient([try found("1.4.0"), try found("1.4.0")])
    var opened = 0
    let updates = try model(client) { _ in opened += 1 }
    await updates.checkNow()
    if button == "Later" { updates.later() } else { updates.download() }
    #expect(updates.notice == nil)
    #expect(opened == (button == "Later" ? 0 : 1))

    await updates.checkNow()
    #expect(updates.notice == .available(try version("1.4.0")))
    #expect(client.callCount == 2)
}

@Test("Dismiss closes the strip and asks nothing", .spec("UPD-01"))
func dismissCloses() async throws {
    let client = FakeLatestReleaseClient([.failure(.unreachable), try found("1.3.0")])
    let updates = try model(client)
    for calls in 1...2 {
        await updates.checkNow()
        #expect(updates.notice != nil)
        updates.dismiss()
        #expect(updates.notice == nil)
        #expect(client.callCount == calls)
    }
}

@Test(
    "Try Again runs one new check, and the failure stays until its answer", .spec("UPD-01"), .timeLimit(.minutes(3)))
func tryAgainChecksOnce() async throws {
    let client = FakeLatestReleaseClient([.failure(.unreachable), try found("1.4.0"), .failure(.unreachable)])
    let updates = try model(client)
    await updates.checkNow()
    #expect(updates.notice == .failed)

    client.suspend()
    var isAnswered = false
    Task {
        await updates.tryAgain()
        isAnswered = true
    }
    try await waitWhile { client.callCount < 2 }
    // No empty strip, and no new answer, while it waits.
    #expect(updates.notice == .failed)
    #expect(updates.isChecking)
    client.resume()
    try await waitWhile { !isAnswered }
    #expect(updates.notice == .available(try version("1.4.0")))
    #expect(client.callCount == 2)
}

// MARK: - While a check runs

@Test(
    "the command is disabled while its check runs, and only then", .spec("UPD-01"), .timeLimit(.minutes(3)),
    arguments: [true, false])
func checkingWhileItRuns(isAnswered: Bool) async throws {
    let client = FakeLatestReleaseClient([isAnswered ? try found("1.4.0") : .failure(.timedOut)])
    client.suspend()
    let updates = try model(client)
    #expect(!updates.isChecking)
    let check = try await MenuCheck.start(updates)
    try await waitWhile { client.callCount < 1 }
    #expect(updates.isChecking)
    #expect(!check.isAnswered)
    #expect(updates.notice == nil)
    client.resume()
    try await check.finish()
    #expect(!updates.isChecking)
    #expect(updates.notice == (isAnswered ? .available(try version("1.4.0")) : .failed))
}

@Test("two menu checks at once make one request, and both wait for it", .spec("UPD-01"), .timeLimit(.minutes(3)))
func twoChecksShareOneRequest() async throws {
    // A second request would get the second answer, which says something else.
    let client = FakeLatestReleaseClient([try found("1.4.0"), .failure(.unreachable)])
    client.suspend()
    let updates = try model(client)
    let first = try await MenuCheck.start(updates)
    let second = try await MenuCheck.start(updates)
    try await waitWhile { client.callCount < 1 }
    #expect(!first.isAnswered && !second.isAnswered)

    client.resume()
    try await first.finish()
    try await second.finish()
    #expect(client.callCount == 1)
    #expect(updates.notice == .available(try version("1.4.0")))
    #expect(!updates.isChecking)
}

// AC9: the answer shows also after Later. Closing the old strip isn't Cancel.
@Test(
    "Later during a check closes the strip, and the check's answer still shows", .spec("UPD-01"),
    .timeLimit(.minutes(3)))
func laterDuringACheck() async throws {
    let client = FakeLatestReleaseClient([try found("1.4.0"), try found("1.5.0")])
    let updates = try model(client)
    await updates.checkNow()
    client.suspend()
    let check = try await MenuCheck.start(updates)
    try await waitWhile { client.callCount < 2 }
    #expect(updates.notice == .available(try version("1.4.0")))
    updates.later()
    #expect(updates.notice == nil)
    #expect(updates.isChecking)

    client.resume()
    try await check.finish()
    #expect(updates.notice == .available(try version("1.5.0")))
    #expect(client.callCount == 2)
}

// MARK: - Cancel

@Test(
    "Cancel stops the request and shows no failure, and closes a strip that was there", .spec("UPD-01"),
    .timeLimit(.minutes(3)), arguments: [nil, "1.4.0"] as [String?])
func cancelStopsTheRequest(earlier: String?) async throws {
    let client = FakeLatestReleaseClient(
        (try earlier.map { [try found($0)] } ?? []) + [.failure(.unreachable), try found("1.5.0")])
    let updates = try model(client)
    if earlier != nil { await updates.checkNow() }
    let calls = client.callCount
    client.suspend()
    let check = try await MenuCheck.start(updates)
    try await waitWhile { client.callCount == calls }

    updates.cancelCheck()
    #expect(updates.notice == nil)
    #expect(!updates.isChecking)
    // Nobody lets this client answer: the check ends only because its request was stopped.
    try await check.finish()
    #expect(updates.notice == nil)
    #expect(!updates.isChecking)
    #expect(client.callCount == calls + 1)

    // Cancel was for that check only: the command asks again.
    client.resume()
    await updates.checkNow()
    #expect(updates.notice == .available(try version("1.5.0")))
    #expect(client.callCount == calls + 2)
}

@Test("a check that was stopped is never shown as a failure", .spec("UPD-01"))
func cancelledIsNoFailure() async throws {
    let updates = try model(FakeLatestReleaseClient([.failure(.cancelled)]))
    await updates.checkNow()
    #expect(updates.notice == nil)
    #expect(!updates.isChecking)
}

@Test(
    "an answer arriving after Cancel changes nothing", .spec("UPD-01"), .timeLimit(.minutes(3)),
    arguments: LateAnswer.allCases)
func lateAnswerAfterCancel(late: LateAnswer) async throws {
    let server = LateAnswers()
    let updates = try model(server)
    let check = try await MenuCheck.start(updates)
    try await waitWhile { server.callCount < 1 }
    updates.cancelCheck()
    #expect(server.isCancelled(0))

    server.answerAll(try late.answer())
    try await check.finish()
    #expect(updates.notice == nil)
    #expect(!updates.isChecking)
    #expect(server.callCount == 1)
}

@Test(
    "an answer arriving after Cancel changes nothing for a second check that is already running", .spec("UPD-01"),
    .timeLimit(.minutes(3)), arguments: LateAnswer.allCases)
func lateAnswerDuringASecondCheck(late: LateAnswer) async throws {
    let server = LateAnswers()
    let updates = try model(server)
    let first = try await MenuCheck.start(updates)
    try await waitWhile { server.callCount < 1 }
    updates.cancelCheck()
    // Cancelled, so it's a new request: the first one's answer is never shared.
    let second = try await MenuCheck.start(updates)
    try await waitWhile { server.callCount < 2 }
    #expect(updates.isChecking)

    server.answer(0, try late.answer())
    try await first.finish()
    #expect(updates.notice == nil)
    #expect(updates.isChecking)
    #expect(!second.isAnswered)
    #expect(!server.isCancelled(1))

    // The second check is still the one to share.
    let third = try await MenuCheck.start(updates)
    server.answerAll(try found("1.3.0"))
    try await second.finish()
    try await third.finish()
    #expect(server.callCount == 2)
    #expect(updates.notice == .newest)
    #expect(!updates.isChecking)
}

// MARK: - Checking for a new version… (AC9: after 300 ms the strip says it is checking)

/// The ways a person comes to wait for a check.
enum WaitingPerson: CaseIterable {
    /// Chose Check for Updates… while nothing else was going on.
    case asked
    /// Chose it while an automatic check was running, and had been for ten seconds.
    case joined
    /// Pressed Try Again in the strip of a check that failed.
    case triedAgain

    /// What the strip says when they start to wait.
    var noticeBefore: UpdatesModel.Notice? { self == .triedAgain ? .failed : nil }
    /// The requests made once their check is running.
    var requests: Int { self == .triedAgain ? 2 : 1 }

    /// Returns once their 300 ms are running. `answer` is held back until the test lets it go with `resume()`.
    func start(answer: UpdateAnswer) async throws -> (mac: TestMac, client: StrictClient, check: MenuCheck) {
        let mac = TestMac(checksDaily: self == .joined ? true : nil)
        let client = StrictClient((self == .triedAgain ? [.failure(.unreachable)] : []) + [answer])
        if self != .triedAgain { client.suspend() }
        try mac.launch(client)
        switch self {
        case .asked: break
        case .joined:
            try await waitWhile { client.callCount < 1 }
            await mac.pass(.seconds(10))
        case .triedAgain:
            await mac.updates.checkNow()
            client.suspend()
        }
        let check = try await MenuCheck.start(mac.updates, isTryingAgain: self == .triedAgain)
        try await waitWhile { client.callCount < requests }
        try await mac.untilAsleep()
        return (mac, client, check)
    }

    /// The sleeps that belong on the clock once their check is over: the next automatic check's, if there is one.
    var sleepsAfterwards: Int { self == .joined ? 1 : 0 }
}

@Test(
    "says it is checking only after 300 ms, and until there is an answer", .spec("UPD-01"), .timeLimit(.minutes(3)),
    arguments: WaitingPerson.allCases, UpdateFinding.allCases)
func saysCheckingAfter300Milliseconds(person: WaitingPerson, finding: UpdateFinding) async throws {
    let (mac, client, check) = try await person.start(answer: try finding.answer)
    #expect(mac.updates.notice == person.noticeBefore)
    // For someone who joined a check, the time counts from their command: that check had begun long before.
    await mac.pass(.milliseconds(299))
    #expect(mac.updates.notice == person.noticeBefore)
    #expect(mac.updates.isChecking)
    await mac.pass(.milliseconds(1))
    try await waitUntil { mac.updates.notice == .checking }
    // It stays for as long as the check takes.
    await mac.pass(.seconds(14))
    #expect(mac.updates.notice == .checking)
    #expect(mac.updates.isChecking && !check.isAnswered)

    client.resume()
    try await check.finish()
    #expect(mac.updates.notice == (try finding.notice))
    #expect(!mac.updates.isChecking)
    #expect(client.callCount == person.requests)
}

@Test(
    "asking again doesn't restart the 300 ms, nor take the strip away", .spec("UPD-01"), .timeLimit(.minutes(3)),
    arguments: WaitingPerson.allCases)
func askingAgainWhileWaiting(person: WaitingPerson) async throws {
    let (mac, client, first) = try await person.start(answer: try found("1.4.0"))
    await mac.pass(.milliseconds(200))
    let second = try await MenuCheck.start(mac.updates)
    await mac.pass(.milliseconds(99))
    #expect(mac.updates.notice == person.noticeBefore)
    await mac.pass(.milliseconds(1))
    try await waitUntil { mac.updates.notice == .checking }

    let third = try await MenuCheck.start(mac.updates, isTryingAgain: true)
    #expect(mac.updates.notice == .checking)
    await mac.pass(.milliseconds(300))
    #expect(mac.updates.notice == .checking)
    client.resume()
    for check in [first, second, third] { try await check.finish() }
    #expect(mac.updates.notice == (try UpdateFinding.newer.notice))
    #expect(client.callCount == person.requests)
}

/// What starts a check that nobody is waiting for.
enum AutomaticStart: CaseIterable { case launch, checkDaily, nextDay }

@Test(
    "an automatic check never says it is checking, however long it takes", .spec("UPD-01"), .timeLimit(.minutes(3)),
    arguments: AutomaticStart.allCases)
func automaticCheckIsSilent(start: AutomaticStart) async throws {
    let mac = TestMac(launchedBefore: true, checksDaily: start == .checkDaily ? nil : true)
    // Yesterday's check found a version, which is still on show when the next one runs.
    let before: UpdatesModel.Notice? = start == .nextDay ? try UpdateFinding.newer.notice : nil
    let client = StrictClient((start == .nextDay ? [try found("1.4.0")] : []) + [try found("1.5.0")])
    if start != .nextDay { client.suspend() }
    try mac.launch(client)
    switch start {
    case .launch: break
    case .checkDaily: mac.updates.answer(checkDaily: true)
    case .nextDay:
        try await waitUntil { mac.updates.notice != nil }
        try await mac.untilAsleep()
        client.suspend()
        await mac.pass(hours(24))
    }
    let calls = start == .nextDay ? 2 : 1
    try await waitWhile { client.callCount < calls }
    for wait in [.milliseconds(300), .seconds(1), .seconds(15), minutes(60)] {
        await mac.pass(wait)
        #expect(mac.updates.notice == before)
        #expect(!mac.updates.isChecking)
    }
    client.resume()
    let newer = try version("1.5.0")
    try await waitUntil { mac.updates.notice == .available(newer) }
    #expect(client.callCount == calls)
}

@Test(
    "an answer within 300 ms never shows that it was checking", .spec("UPD-01"), .timeLimit(.minutes(3)),
    arguments: WaitingPerson.allCases, UpdateFinding.allCases)
func fastAnswer(person: WaitingPerson, finding: UpdateFinding) async throws {
    let (mac, client, check) = try await person.start(answer: try finding.answer)
    await mac.pass(.milliseconds(299))
    #expect(mac.updates.notice == person.noticeBefore)
    client.resume()
    try await check.finish()
    let said = try finding.notice
    #expect(mac.updates.notice == said)
    // The 300 ms end with the answer: their end never comes.
    if person == .joined { try await mac.untilAsleep() }
    await settle()
    #expect(mac.clock.pendingSleepCount == person.sleepsAfterwards)
    for wait in [.milliseconds(1), .milliseconds(300), .seconds(10)] as [Duration] {
        await mac.pass(wait)
        #expect(mac.updates.notice == said)
    }
}

// The two can meet: the clock has reached the 300 ms and the answer is there, and the model has yet to hear of either.
@Test(
    "an answer in the very moment the 300 ms end is what stays in the strip", .spec("UPD-01"),
    .timeLimit(.minutes(3)), arguments: UpdateFinding.allCases, [true, false])
func answerAsTheWaitEnds(finding: UpdateFinding, isAnswerFirst: Bool) async throws {
    let (mac, client, check) = try await WaitingPerson.asked.start(answer: try finding.answer)
    if isAnswerFirst { client.resume() }
    mac.clock.advance(by: .milliseconds(300))
    if !isAnswerFirst { client.resume() }
    try await check.finish()
    await settle()
    let said = try finding.notice
    #expect(mac.updates.notice == said)
    #expect(!mac.updates.isChecking)
    await mac.pass(.seconds(10))
    #expect(mac.updates.notice == said)
    #expect(mac.clock.pendingSleepCount == 0)
}

/// When a person cancels: before the strip says it is checking, in the moment it would, or once it does.
enum CancelMoment: CaseIterable { case before, asTheWaitEnds, after }

@Test(
    "Cancel closes the strip, or keeps it from opening, and nothing follows", .spec("UPD-01"),
    .timeLimit(.minutes(3)), arguments: WaitingPerson.allCases, CancelMoment.allCases)
func cancelWhileWaiting(person: WaitingPerson, moment: CancelMoment) async throws {
    let (mac, client, check) = try await person.start(answer: .failure(.unreachable))
    switch moment {
    case .before: await mac.pass(.milliseconds(299))
    case .asTheWaitEnds: mac.clock.advance(by: .milliseconds(300))
    case .after:
        await mac.pass(.milliseconds(300))
        try await waitUntil { mac.updates.notice == .checking }
    }
    mac.updates.cancelCheck()
    #expect(mac.updates.notice == nil)
    #expect(!mac.updates.isChecking)
    // Nobody lets this client answer: the check ends only because its request was stopped.
    try await check.finish()
    if person == .joined { try await mac.untilAsleep() }
    await settle()
    #expect(mac.clock.pendingSleepCount == person.sleepsAfterwards)
    for wait in [.milliseconds(1), .milliseconds(300), .seconds(10)] as [Duration] {
        await mac.pass(wait)
        #expect(mac.updates.notice == nil)
        #expect(!mac.updates.isChecking)
    }
    #expect(client.callCount == person.requests)
}

// The strip says one thing at a time, and the wait the person is in comes first. Cancel closes all of it but the
// question, which only an answer closes (AC2).
@Test(
    "it stands in front of the question and of an earlier answer, and after Cancel an unanswered question is back",
    .spec("UPD-01", "UPD-02"), .timeLimit(.minutes(3)), arguments: [true, false],
    [nil, .newer, .nothingNewer, .failure] as [UpdateFinding?])
func checkingStandsInFront(isAsking: Bool, earlier: UpdateFinding?) async throws {
    let mac = TestMac(launchedBefore: isAsking)
    let client = StrictClient((try earlier.map { [try $0.answer] } ?? []) + [try found("1.5.0"), try found("1.5.0")])
    try mac.launch(client)
    let question: UpdatesModel.Notice? = isAsking ? .question : nil
    #expect(mac.updates.notice == question)
    if earlier != nil { await mac.updates.checkNow() }
    let before = try earlier.map { try $0.notice } ?? question

    for isCancelled in [true, false] {
        client.suspend()
        let check = try await MenuCheck.start(mac.updates)
        try await mac.untilAsleep()
        await mac.pass(.milliseconds(299))
        // The second time nothing is left of the earlier answer: Cancel has closed it.
        #expect(mac.updates.notice == (isCancelled ? before : question))
        await mac.pass(.milliseconds(1))
        try await waitUntil { mac.updates.notice == .checking }
        if isCancelled { mac.updates.cancelCheck() } else { client.resume() }
        try await check.finish()
        let newer = try version("1.5.0")
        #expect(mac.updates.notice == (isCancelled ? question : .available(newer)))
    }
    mac.updates.later()
    #expect(mac.updates.notice == question)
    #expect(mac.savedChoice == nil)  // waiting and cancelling answer nothing
}

@Test(
    "a wait that is over changes nothing for a second check, which has 300 ms of its own", .spec("UPD-01"),
    .timeLimit(.minutes(3)), arguments: ["Cancel", "an answer"], [200, 300])
func secondCheckHasItsOwnWait(firstEndsWith end: String, after milliseconds: Int) async throws {
    let mac = TestMac()
    let client = StrictClient([try found("1.3.0"), try found("1.4.0")])
    client.suspend()
    try mac.launch(client)
    let first = try await MenuCheck.start(mac.updates)
    try await waitWhile { client.callCount < 1 }
    try await mac.untilAsleep()
    // After 200 ms, the first 300 would be over 100 ms into the second check. After 300 they are over, and the model
    // hears of it when the second check has begun.
    mac.clock.advance(by: .milliseconds(milliseconds))
    if end == "Cancel" {
        mac.updates.cancelCheck()
    } else {
        client.resume()
        try await first.finish()
        client.suspend()
    }
    let before: UpdatesModel.Notice? = end == "Cancel" ? nil : .newest
    let second = try await MenuCheck.start(mac.updates)
    try await waitWhile { client.callCount < 2 }
    try await mac.untilAsleep()
    for wait in [.zero, .milliseconds(100), .milliseconds(199)] as [Duration] {
        await mac.pass(wait)
        #expect(mac.updates.notice == before)
    }
    await mac.pass(.milliseconds(1))
    try await waitUntil { mac.updates.notice == .checking }
    client.resume()
    try await second.finish()
    #expect(mac.updates.notice == (try UpdateFinding.newer.notice))
    #expect(first.isAnswered)
}

@Test(
    "after an answer or a Cancel, the model sleeps only until the next daily check", .spec("UPD-01"),
    .timeLimit(.minutes(3)), arguments: [nil, .newer, .failure] as [UpdateFinding?], [299, 300])
func onlyTheDailySleepIsLeft(finding: UpdateFinding?, after milliseconds: Int) async throws {
    let mac = TestMac(checksDaily: true, lastAnswer: hours(1))
    let client = StrictClient([try finding?.answer ?? found("1.3.0")])
    client.suspend()
    try mac.launch(client)
    try await mac.untilAsleep()
    let check = try await MenuCheck.start(mac.updates)
    try await waitWhile { client.callCount < 1 }
    try await mac.untilAsleep(sleeps: 2)
    await mac.pass(.milliseconds(milliseconds))
    if finding == nil { mac.updates.cancelCheck() } else { client.resume() }
    try await check.finish()
    try await mac.untilAsleep()
    await settle()
    #expect(mac.clock.pendingSleepCount == 1)
}
