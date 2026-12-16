import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteTestSupport
import SuiteUpdates
import Testing

// The question about daily checks, and the checks that follow a yes (AC1–AC9 and AC19–AC21 of
// the spec of UPD-01…03). What a menu check says is in `UpdatesModelTests`.
//
// Nearly every model here asks a `StrictClient`, which records an issue for a request nobody may make. Nothing waits in
// real time, asks tallhorn.app, opens a browser or leaves a preference file.

/// How a menu check can end for someone with the question still open.
enum MenuCheckEnd: CaseIterable {
    case later, download, dismiss, dismissFailure, cancel

    var finding: UpdateFinding {
        switch self {
        case .later, .download, .cancel: .newer
        case .dismiss: .nothingNewer
        case .dismissFailure: .failure
        }
    }

    /// Chooses Check for Updates…, and closes the strip that answers it. `client` has one answer left: `finding`'s.
    func run(on updates: UpdatesModel, _ client: StrictClient) async throws {
        guard self != .cancel else {
            let calls = client.callCount
            client.suspend()
            let check = try await MenuCheck.start(updates)
            try await waitWhile { client.callCount == calls }
            updates.cancelCheck()
            try await check.finish()
            return client.resume()
        }
        await updates.checkNow()
        // The answer stands in front of the question.
        let said = try finding.notice
        #expect(updates.notice == said)
        switch self {
        case .later: updates.later()
        case .download: updates.download()
        case .dismiss, .dismissFailure, .cancel: updates.dismiss()
        }
    }
}

// MARK: - The question

@Test("the first launch asks nothing and requests nothing", .spec("UPD-02"), .timeLimit(.minutes(3)))
func firstLaunchAsksNothing() async throws {
    let mac = TestMac()
    try mac.launch(StrictClient())
    #expect(mac.updates.notice == nil)
    // A check that starts by itself would have asked by now, and a question that only comes later would show.
    await mac.pass(hours(72))
    #expect(mac.updates.notice == nil)
    #expect(!mac.updates.isChecking)
    #expect(!mac.updates.checksDaily)
    #expect(mac.preferences.savedKeys == ["updates.hasLaunched"])
}

@Test("the second launch asks, and requests nothing", .spec("UPD-02"), .timeLimit(.minutes(3)))
func secondLaunchAsks() async throws {
    let mac = TestMac()
    try mac.launch(StrictClient())
    await mac.pass(minutes(5))
    try mac.launch(StrictClient())
    #expect(mac.updates.notice == .question)
    // An unanswered question is no yes, however long it stands there.
    await mac.pass(hours(72))
    #expect(mac.updates.notice == .question)
    #expect(!mac.updates.isChecking)
    #expect(!mac.updates.checksDaily)
    // Nothing is saved as an answer, or the next launch couldn't ask again.
    #expect(mac.preferences.savedKeys == ["updates.hasLaunched"])
}

@Test("the question returns at every launch until answered", .spec("UPD-02"), .timeLimit(.minutes(3)))
func questionReturnsUntilAnswered() async throws {
    let mac = TestMac()
    var asked: [Bool] = []
    for launch in 1...6 {
        try mac.launch(StrictClient())
        asked.append(mac.updates.notice == .question)
        if launch == 4 { mac.updates.answer(checkDaily: false) }
        await mac.pass(hours(1))
    }
    #expect(asked == [false, true, true, true, false, false])
}

@Test(
    "Check Daily closes the question for good and checks once, even five minutes after a menu check", .spec("UPD-02"),
    .timeLimit(.minutes(3)), arguments: [false, true])
func checkDailyChecksAtOnce(afterMenuCheck: Bool) async throws {
    let mac = TestMac(launchedBefore: true)
    let calls = afterMenuCheck ? 2 : 1
    let client = StrictClient(Array(repeating: try found("1.3.0"), count: calls))
    try mac.launch(client)
    if afterMenuCheck {
        await mac.updates.checkNow()
        mac.updates.dismiss()
        await mac.pass(minutes(5))
    }
    #expect(mac.updates.notice == .question)

    mac.updates.answer(checkDaily: true)
    #expect(mac.updates.notice == nil)
    #expect(mac.updates.checksDaily)
    // At once: no time passes here. And once: a second click, or the switch set to what it is, starts nothing.
    mac.updates.answer(checkDaily: true)
    try await waitWhile { client.callCount < calls }
    try await waitWhile { mac.lastCheck != mac.date }
    mac.updates.checksDaily = true
    await settle()
    #expect(client.callCount == calls)
    // Nobody asked to hear that this is the newest version.
    #expect(mac.updates.notice == nil)

    await mac.pass(hours(1))
    try mac.launch(StrictClient())
    await settle()
    #expect(mac.updates.notice == nil)
    #expect(mac.updates.checksDaily)
}

@Test("Don't Check closes the question for good and never checks", .spec("UPD-02"), .timeLimit(.minutes(3)))
func dontCheckNeverChecks() async throws {
    let mac = TestMac(launchedBefore: true)
    try mac.launch(StrictClient())
    mac.updates.answer(checkDaily: false)
    for _ in 1...3 {
        #expect(mac.updates.notice == nil)
        #expect(!mac.updates.checksDaily)
        #expect(mac.savedChoice == false)
        // Long enough for a retry, and for a daily check.
        for wait in [minutes(60), hours(24), hours(72)] { await mac.pass(wait) }
        #expect(mac.updates.notice == nil)
        try mac.launch(StrictClient())
    }
}

@Test(
    "the Settings switch answers the question either way, also before it was asked", .spec("UPD-02"),
    .timeLimit(.minutes(3)), arguments: [1, 2], [true, false])
func settingsSwitchAnswers(launch: Int, isOn: Bool) async throws {
    let mac = TestMac(launchedBefore: launch == 2)
    let client = StrictClient(isOn ? [try found("1.3.0")] : [])
    try mac.launch(client)
    #expect(mac.updates.notice == (launch == 2 ? .question : nil))
    #expect(!mac.updates.checksDaily)  // off while there's no answer

    mac.updates.checksDaily = isOn
    #expect(mac.updates.notice == nil)
    #expect(mac.updates.checksDaily == isOn)
    if isOn { try await waitWhile { mac.lastCheck == nil } }
    await settle()
    #expect(client.callCount == (isOn ? 1 : 0))

    for _ in 1...2 {
        try mac.launch(StrictClient())
        await settle()
        #expect(mac.updates.notice == nil)
        #expect(mac.updates.checksDaily == isOn)
    }
}

@Test(
    "turning the switch off ends the daily checks for good, and turning it on again checks at once",
    .spec("UPD-01", "UPD-02"), .timeLimit(.minutes(3)))
func switchOffAndOn() async throws {
    let mac = TestMac(checksDaily: true)
    let client = StrictClient([try found("1.3.0")])
    try mac.launch(client)
    try await waitWhile { mac.lastCheck == nil }
    try await mac.untilAsleep()

    mac.updates.checksDaily = false
    // The next daily check was already on its way.
    await mac.pass(hours(72))
    #expect(client.callCount == 1)
    let later = StrictClient([try found("1.3.0"), try found("1.3.0")])
    try mac.launch(later)
    await mac.pass(minutes(5))
    #expect(later.callCount == 0)

    mac.updates.checksDaily = true
    try await waitWhile { mac.lastCheck != mac.date }
    #expect(later.callCount == 1)
    #expect(mac.updates.notice == nil)  // and it doesn't ask the question again
    try await mac.untilAsleep()
    await mac.pass(hours(24))
    try await waitWhile { later.callCount < 2 }
}

// AC20, and AC2: Check for Updates… is no agreement to daily checks.
@Test(
    "closing a menu check's answer brings the question back, until that is answered", .spec("UPD-01", "UPD-02"),
    .timeLimit(.minutes(3)), arguments: MenuCheckEnd.allCases)
func questionIsBackAfterAMenuCheck(end: MenuCheckEnd) async throws {
    let mac = TestMac(launchedBefore: true)
    let client = StrictClient([try end.finding.answer, try end.finding.answer])
    var opened = 0
    try mac.launch(client) { _ in opened += 1 }
    #expect(mac.updates.notice == .question)
    try await end.run(on: mac.updates, client)
    #expect(mac.updates.notice == .question)
    #expect(mac.savedChoice == nil)
    #expect(opened == (end == .download ? 1 : 0))

    // Once it's answered there is nothing to bring back.
    mac.updates.answer(checkDaily: false)
    #expect(mac.updates.notice == nil)
    try await end.run(on: mac.updates, client)
    #expect(mac.updates.notice == nil)
}

@Test(
    "without a yes nothing is asked by itself: not after days, not after a menu check, not after a relaunch",
    .spec("UPD-02"), .timeLimit(.minutes(3)), arguments: [nil, false] as [Bool?], MenuCheckEnd.allCases)
func nothingWithoutConsent(answer: Bool?, end: MenuCheckEnd) async throws {
    let mac = TestMac(launchedBefore: true)
    let client = StrictClient([try end.finding.answer])
    try mac.launch(client) { _ in }
    if let answer { mac.updates.answer(checkDaily: answer) }
    await mac.pass(hours(72))
    #expect(client.callCount == 0)

    try await end.run(on: mac.updates, client)
    // The moments a retry and a daily check would come, had the menu check started a schedule.
    for wait in [minutes(60), hours(24), hours(72)] { await mac.pass(wait) }
    #expect(client.callCount == 1)
    #expect(mac.updates.notice == (answer == nil ? .question : nil))

    // The last answer is days old now, or there was none: a launch that only looked at that would check.
    try mac.launch(StrictClient())
    await mac.pass(hours(72))
    #expect(mac.updates.notice == (answer == nil ? .question : nil))
    #expect(!mac.updates.checksDaily)
    #expect(mac.savedChoice == answer)
}

// The Settings switch is there while a menu check runs, whatever the strip says then.
@Test(
    "answering the question during a menu check leaves one request, and its answer shows", .spec("UPD-01", "UPD-02"),
    .timeLimit(.minutes(3)), arguments: [true, false], [UpdateFinding.nothingNewer, .failure])
func questionAnsweredDuringAMenuCheck(checkDaily: Bool, finding: UpdateFinding) async throws {
    let mac = TestMac(launchedBefore: true)
    let client = StrictClient([try finding.answer] + (checkDaily ? [try found("1.3.0")] : []))
    client.suspend()
    try mac.launch(client)
    let check = try await MenuCheck.start(mac.updates)
    try await waitWhile { client.callCount < 1 }
    mac.updates.answer(checkDaily: checkDaily)
    await settle()
    #expect(client.callCount == 1)
    #expect(!check.isAnswered)

    client.resume()
    try await check.finish()
    #expect(mac.updates.notice == (try finding.notice))
    #expect(mac.updates.checksDaily == checkDaily)
    guard checkDaily else { return await mac.pass(hours(72)) }
    try await mac.untilAsleep()
    await mac.pass(finding == .failure ? minutes(60) : hours(24))
    try await waitWhile { client.callCount < 2 }
}

// MARK: - When a check is due

@Test(
    "no check at 23 h 59 min, one at 24 h, in a fresh launch", .spec("UPD-01"), .timeLimit(.minutes(3)),
    arguments: [(nil, true), (0, false), (23 * 60 + 59, false), (24 * 60, true), (30 * 24 * 60, true)]
        as [(Int?, Bool)])
func dueAtLaunch(minutesSinceAnswer: Int?, isDue: Bool) async throws {
    let mac = TestMac(checksDaily: true, lastAnswer: minutesSinceAnswer.map(minutes))
    let client = StrictClient([try found("1.3.0")])
    try mac.launch(client)
    if !isDue {
        await settle()
        #expect(client.callCount == 0)
        #expect(mac.updates.notice == nil)
        // It waits only for what is left of the 24 hours.
        try await mac.untilAsleep()
        await mac.pass(minutes(24 * 60 - (minutesSinceAnswer ?? 0)))
    }
    try await waitWhile { client.callCount < 1 }
    try await waitWhile { mac.lastCheck != mac.date }
    await settle()
    #expect(client.callCount == 1)
}

@Test(
    "no check at 23 h 59 min, one at 24 h, in an app kept running", .spec("UPD-01"), .timeLimit(.minutes(3)))
func dueWhileRunning() async throws {
    let mac = TestMac(checksDaily: true)
    let client = StrictClient(Array(repeating: try found("1.3.0"), count: 4))
    try mac.launch(client)
    for calls in 1...3 {
        try await waitWhile { client.callCount < calls }
        try await waitWhile { mac.lastCheck != mac.date }
        try await mac.untilAsleep()
        await mac.pass(hours(23) + minutes(59))
        #expect(client.callCount == calls)
        await mac.pass(minutes(1))
    }
    try await waitWhile { client.callCount < 4 }
}

@Test(
    "a failed automatic check shows nothing and waits 60 minutes", .spec("UPD-01"), .timeLimit(.minutes(3)),
    arguments: [.unreachable, .timedOut, .status(404), .invalid, .cancelled] as [UpdateCheckError])
func failureIsTriedAgain(error: UpdateCheckError) async throws {
    let mac = TestMac(checksDaily: true)
    let client = StrictClient([.failure(error), .failure(error), try found("1.3.0"), try found("1.3.0")])
    try mac.launch(client)
    for calls in 1...2 {
        try await waitWhile { client.callCount < calls }
        try await mac.untilAsleep()
        #expect(mac.updates.notice == nil)
        #expect(!mac.updates.isChecking)
        #expect(mac.lastCheck == nil)  // it got no answer
        await mac.pass(minutes(60) - .seconds(1))
        #expect(client.callCount == calls)
        await mac.pass(.seconds(1))
    }
    // The third try gets an answer, and the next check is a day later, not an hour.
    try await waitWhile { mac.lastCheck != mac.date }
    #expect(client.callCount == 3)
    try await mac.untilAsleep()
    await mac.pass(hours(23) + minutes(59))
    #expect(client.callCount == 3)
    await mac.pass(minutes(1))
    try await waitWhile { client.callCount < 4 }
}

@Test("a relaunch after a failure checks at once", .spec("UPD-01"), .timeLimit(.minutes(3)))
func relaunchAfterFailure() async throws {
    let mac = TestMac(checksDaily: true, lastAnswer: hours(25))
    let first = StrictClient([.failure(.unreachable)])
    try mac.launch(first)
    try await waitWhile { first.callCount < 1 }
    try await mac.untilAsleep()
    await mac.pass(minutes(1))
    // The hour's wait isn't saved.
    let second = StrictClient([try found("1.4.0")])
    try mac.launch(second)
    try await waitUntil { mac.updates.notice != nil }
    #expect(mac.updates.notice == (try UpdateFinding.newer.notice))
    #expect(second.callCount == 1)
}

// The last row of the spec's Decisions log, on AC5 and AC6.
@Test(
    "after Check Daily's check failed, the app tries again in 60 minutes, and a relaunch goes by the last answer",
    .spec("UPD-01"), .timeLimit(.minutes(3)), arguments: [false, true])
func failureSoonAfterAnAnswer(isRelaunched: Bool) async throws {
    let mac = TestMac(launchedBefore: true)
    var client = StrictClient([try found("1.3.0"), .failure(.unreachable), try found("1.3.0")])
    try mac.launch(client)
    await mac.updates.checkNow()
    mac.updates.dismiss()
    let answered = mac.date
    await mac.pass(minutes(5))
    mac.updates.answer(checkDaily: true)
    try await waitWhile { client.callCount < 2 }
    try await mac.untilAsleep()
    #expect(mac.updates.notice == nil)
    #expect(mac.lastCheck == answered)

    var calls = 2
    if isRelaunched {
        client = StrictClient([try found("1.3.0")])
        calls = 0
        try mac.launch(client)
        try await mac.untilAsleep()
    }
    // The running app's retry is due 60 minutes after the failure; the relaunch's check 24 hours after the answer.
    await mac.pass((isRelaunched ? hours(23) + minutes(55) : minutes(60)) - minutes(1))
    #expect(client.callCount == calls)
    await mac.pass(minutes(1))
    try await waitWhile { client.callCount < calls + 1 }
}

// MARK: - The date and the clock

// AC19. A last check that lies in the future says nothing about how long ago it was.
@Test(
    "when the clock was set back, so that the last check lies in the future, the next launch checks again",
    .spec("UPD-01"), .timeLimit(.minutes(3)), arguments: [1, 24 * 60, 365 * 24 * 60])
func lastCheckInTheFuture(minutesAhead: Int) async throws {
    let mac = TestMac(checksDaily: true, lastAnswer: minutes(-minutesAhead))
    let client = StrictClient([try found("1.3.0"), try found("1.3.0")])
    try mac.launch(client)
    // At once: no time passes here.
    try await waitWhile { mac.lastCheck != mac.date }
    #expect(client.callCount == 1)
    // From here on the days count again.
    try await mac.untilAsleep()
    await mac.pass(hours(23) + minutes(59))
    #expect(client.callCount == 1)
    await mac.pass(minutes(1))
    try await waitWhile { client.callCount < 2 }
}

@Test(
    "a running app whose date was set back checks when its sleep ends", .spec("UPD-01"), .timeLimit(.minutes(3)))
func dateSetBackWhileRunning() async throws {
    let mac = TestMac(checksDaily: true, lastAnswer: .zero)
    let client = StrictClient([try found("1.3.0")])
    try mac.launch(client)
    try await mac.untilAsleep()
    mac.date -= 48 * 60 * 60
    await mac.pass(hours(24))
    // The last check lies a day in the future, so "not yet 24 hours ago" would be true for another two days.
    try await waitWhile { mac.lastCheck != mac.date }
    #expect(client.callCount == 1)
}

@Test(
    "a sleep that ends before the date says 24 hours checks nothing, and the app sleeps on", .spec("UPD-01"),
    .timeLimit(.minutes(3)))
func sleepEndsEarlyByTheDate() async throws {
    let mac = TestMac(checksDaily: true, lastAnswer: .zero)
    let client = StrictClient([try found("1.3.0")])
    try mac.launch(client)
    try await mac.untilAsleep()
    // Set back by four hours, the date says 20 hours when the clock says 24.
    mac.date -= 4 * 60 * 60
    let reads = mac.dateReads
    await mac.pass(hours(24))
    try await waitWhile { mac.dateReads == reads }  // it has judged again
    await settle()
    #expect(client.callCount == 0)

    try await mac.untilAsleep()
    await mac.pass(hours(3) + minutes(59))
    #expect(client.callCount == 0)
    await mac.pass(minutes(1))
    try await waitWhile { client.callCount < 1 }
}

@Test(
    "a date set forward wakes no running app, but a launch goes by it", .spec("UPD-01"), .timeLimit(.minutes(3)),
    arguments: [false, true])
func dateSetForward(isRelaunched: Bool) async throws {
    let mac = TestMac(checksDaily: true, lastAnswer: .zero)
    let client = StrictClient([try found("1.3.0")])
    try mac.launch(client)
    try await mac.untilAsleep()
    mac.date += 48 * 60 * 60
    await settle()
    #expect(client.callCount == 0)
    if isRelaunched { try mac.launch(client) } else { await mac.pass(hours(24)) }
    try await waitWhile { client.callCount < 1 }
    // What's saved is the date, not the time the app has slept.
    try await waitWhile { mac.lastCheck != mac.date }
}

// MARK: - What an automatic check says

@Test(
    "an automatic check that finds 1.4.0 names it, without being asked", .spec("UPD-01"), .timeLimit(.minutes(3)),
    arguments: [nil, "15.0", "27.2"] as [String?])
func automaticCheckFindsNewerVersion(minimumMacOS: String?) async throws {
    let mac = TestMac(checksDaily: true)
    let client = StrictClient([try found("1.4.0", needing: minimumMacOS)])
    client.suspend()
    try mac.launch(client)
    try await waitWhile { client.callCount < 1 }
    // Nobody waits for it, so the menu command stays as it is.
    #expect(!mac.updates.isChecking)
    #expect(mac.updates.notice == nil)
    client.resume()
    try await waitUntil { mac.updates.notice != nil }
    #expect(mac.updates.notice == (try UpdateFinding.newer.notice))
    #expect(mac.updates.currentVersion.description == "1.3.0")
    #expect(client.callCount == 1)
}

@Test(
    "an automatic check that finds nothing newer shows nothing", .spec("UPD-01"), .timeLimit(.minutes(3)),
    arguments: [("1.3.0", nil), ("1.2.9", nil), ("1.4.0", "99.0"), ("1.4.0", "27.2.1")] as [(String, String?)])
func automaticCheckFindsNothing(published: String, minimumMacOS: String?) async throws {
    let mac = TestMac(checksDaily: true)
    let client = StrictClient([try found(published, needing: minimumMacOS)])
    client.suspend()
    try mac.launch(client)
    try await waitWhile { client.callCount < 1 }
    #expect(!mac.updates.isChecking)
    client.resume()
    try await waitWhile { mac.lastCheck == nil }
    await settle()
    #expect(mac.updates.notice == nil)
    #expect(!mac.updates.isChecking)
}

@Test(
    "a version still on show stays through a failed daily check, until one finds another", .spec("UPD-01"),
    .timeLimit(.minutes(3)))
func failureLeavesTheStrip() async throws {
    let mac = TestMac(checksDaily: true)
    let client = StrictClient([try found("1.4.0"), .failure(.unreachable), try found("1.5.0")])
    try mac.launch(client)
    try await waitUntil { mac.updates.notice != nil }
    try await mac.untilAsleep()
    await mac.pass(hours(24))
    try await waitWhile { client.callCount < 2 }
    try await mac.untilAsleep()
    #expect(mac.updates.notice == (try UpdateFinding.newer.notice))
    await mac.pass(minutes(60))
    let other = try version("1.5.0")
    try await waitUntil { mac.updates.notice == .available(other) }
}

/// What each strip says stops being true in its own way: 1.4.0 was withdrawn, 1.3.0 isn't the newest for this Mac any
/// more, the server can be reached again, and macOS 28 isn't asked for now.
@Test(
    "a daily check closes a strip that isn't true any more, and leaves one that is", .spec("UPD-01"),
    .timeLimit(.minutes(3)),
    arguments: [
        (UpdateFinding.newer, UpdateFinding.nothingNewer, false), (.failure, .nothingNewer, false),
        (.needsNewerSystem, .nothingNewer, false), (.nothingNewer, .needsNewerSystem, false),
        (.nothingNewer, .nothingNewer, true), (.needsNewerSystem, .needsNewerSystem, true),
    ])
func dailyCheckClosesAnOldStrip(shown: UpdateFinding, then: UpdateFinding, stays: Bool) async throws {
    let mac = TestMac(checksDaily: true)
    let client = StrictClient([try found("1.3.0"), try shown.answer, try then.answer])
    try mac.launch(client)
    try await waitWhile { client.callCount < 1 }
    try await mac.untilAsleep()
    await mac.updates.checkNow()
    let strip = try shown.notice
    #expect(mac.updates.notice == strip)
    try await mac.untilAsleep()
    await mac.pass(hours(24))
    try await waitWhile { client.callCount < 3 }
    try await mac.untilAsleep()
    #expect(mac.updates.notice == (stays ? strip : nil))
}

@Test(
    "Later and Download… hide the version until the next daily check", .spec("UPD-01"), .timeLimit(.minutes(3)),
    arguments: ["Later", "Download…"])
func hiddenUntilTheNextDailyCheck(closedWith button: String) async throws {
    let mac = TestMac(checksDaily: true)
    let client = StrictClient([try found("1.4.0"), try found("1.4.0")])
    var opened: [String] = []
    try mac.launch(client) { opened.append($0.absoluteString) }
    try await waitUntil { mac.updates.notice != nil }
    if button == "Later" { mac.updates.later() } else { mac.updates.download() }
    #expect(mac.updates.notice == nil)
    try await mac.untilAsleep()
    await mac.pass(hours(23) + minutes(59))
    #expect(mac.updates.notice == nil)
    #expect(client.callCount == 1)
    await mac.pass(minutes(1))
    try await waitUntil { mac.updates.notice != nil }
    #expect(mac.updates.notice == (try UpdateFinding.newer.notice))
    #expect(opened == (button == "Later" ? [] : ["https://tallhorn.app/download"]))
}

@Test(
    "a version that was found isn't remembered: after a relaunch it's back with the next check", .spec("UPD-01"),
    .timeLimit(.minutes(3)))
func versionIsNotRemembered() async throws {
    let mac = TestMac(checksDaily: true)
    try mac.launch(StrictClient([try found("1.4.0")]))
    try await waitUntil { mac.updates.notice != nil }
    await mac.pass(hours(1))
    let client = StrictClient([try found("1.4.0")])
    try mac.launch(client)
    await settle()
    #expect(mac.updates.notice == nil)
    #expect(client.callCount == 0)
    #expect(mac.preferences.savedKeys == ["updates.checksDaily", "updates.hasLaunched", "updates.lastCheck"])
    try await mac.untilAsleep()
    await mac.pass(hours(23))
    try await waitUntil { mac.updates.notice != nil }
}

// MARK: - The menu command and the schedule

@Test("a menu check shows the version again after Later", .spec("UPD-01"), .timeLimit(.minutes(3)))
func menuCheckAfterLater() async throws {
    let mac = TestMac(checksDaily: true)
    let client = StrictClient([try found("1.4.0"), try found("1.4.0")])
    try mac.launch(client)
    try await waitUntil { mac.updates.notice != nil }
    mac.updates.later()
    await mac.updates.checkNow()
    #expect(mac.updates.notice == (try UpdateFinding.newer.notice))
    #expect(client.callCount == 2)
}

@Test(
    "a menu check leaves the daily switch as it was", .spec("UPD-02"), .timeLimit(.minutes(3)),
    arguments: [nil, true, false] as [Bool?])
func menuCheckLeavesTheSwitch(choice: Bool?) async throws {
    let mac = TestMac(launchedBefore: true, checksDaily: choice, lastAnswer: hours(1))
    let client = StrictClient([try found("1.4.0")])
    try mac.launch(client)
    await mac.updates.checkNow()
    #expect(mac.updates.notice == (try UpdateFinding.newer.notice))
    #expect(mac.updates.checksDaily == (choice ?? false))
    #expect(mac.savedChoice == choice)
    // An answer counts, whoever asked.
    #expect(mac.lastCheck == mac.date)
}

@Test(
    "a menu check during an automatic one makes one request and shows its answer", .spec("UPD-01"),
    .timeLimit(.minutes(3)), arguments: UpdateFinding.allCases)
func menuCheckJoinsAnAutomaticOne(finding: UpdateFinding) async throws {
    let mac = TestMac(checksDaily: true)
    let client = StrictClient([try finding.answer, try found("1.3.0")])
    client.suspend()
    try mac.launch(client)
    try await waitWhile { client.callCount < 1 }
    #expect(!mac.updates.isChecking)
    let check = try await MenuCheck.start(mac.updates)
    #expect(mac.updates.isChecking)
    await settle()
    #expect(client.callCount == 1)
    #expect(!check.isAnswered)

    client.resume()
    try await check.finish()
    #expect(mac.updates.notice == (try finding.notice))
    #expect(!mac.updates.isChecking)
    #expect(mac.lastCheck == (finding == .failure ? nil : mac.date))
    // The schedule goes on from this check too.
    try await mac.untilAsleep()
    await mac.pass((finding == .failure ? minutes(60) : hours(24)) - minutes(1))
    #expect(client.callCount == 1)
    await mac.pass(minutes(1))
    try await waitWhile { client.callCount < 2 }
}

@Test("cancelling a joined check waits 60 minutes", .spec("UPD-01"), .timeLimit(.minutes(3)))
func cancellingAJoinedCheck() async throws {
    let mac = TestMac(checksDaily: true)
    let client = StrictClient([try found("1.4.0"), try found("1.3.0")])
    client.suspend()
    try mac.launch(client)
    try await waitWhile { client.callCount < 1 }
    let check = try await MenuCheck.start(mac.updates)
    mac.updates.cancelCheck()
    #expect(mac.updates.notice == nil)
    #expect(!mac.updates.isChecking)
    // Nobody lets this client answer: the check ends only because its request was stopped.
    try await check.finish()
    #expect(mac.updates.notice == nil)
    #expect(mac.lastCheck == nil)

    client.resume()
    try await mac.untilAsleep()
    await mac.pass(minutes(60) - .seconds(1))
    #expect(client.callCount == 1)
    await mac.pass(.seconds(1))
    try await waitWhile { client.callCount < 2 }
}

@Test(
    "a menu check postpones the next daily one by 24 hours", .spec("UPD-01"), .timeLimit(.minutes(3)),
    arguments: [UpdateFinding.newer, .nothingNewer, .needsNewerSystem])
func menuCheckPostponesTheDailyOne(finding: UpdateFinding) async throws {
    let mac = TestMac(checksDaily: true, lastAnswer: hours(10))
    let client = StrictClient([try finding.answer, try found("1.3.0")])
    try mac.launch(client)
    try await mac.untilAsleep()
    await mac.updates.checkNow()
    try await mac.untilAsleep()
    await mac.pass(hours(14))  // the daily check would have come now
    #expect(client.callCount == 1)
    await mac.pass(hours(9) + minutes(59))
    #expect(client.callCount == 1)
    await mac.pass(minutes(1))
    try await waitWhile { client.callCount < 2 }
}

@Test(
    "a menu check that fails or is cancelled leaves the next automatic one where it was", .spec("UPD-01"),
    .timeLimit(.minutes(3)), arguments: ["the daily check", "a retry"], [MenuCheckEnd.dismissFailure, .cancel])
func unansweredMenuCheckPostponesNothing(next: String, end: MenuCheckEnd) async throws {
    let isRetry = next == "a retry"
    let mac = TestMac(checksDaily: true, lastAnswer: hours(isRetry ? 25 : 10))
    let client = StrictClient(
        (isRetry ? [.failure(.unreachable)] : []) + [try end.finding.answer, try found("1.3.0")])
    try mac.launch(client)
    if isRetry { try await waitWhile { client.callCount < 1 } }
    try await mac.untilAsleep()
    let lastCheck = mac.lastCheck
    // The daily check comes in 14 hours, the retry in 60 minutes; the menu check is half an hour from now.
    await mac.pass(minutes(30))
    try await end.run(on: mac.updates, client)
    let calls = client.callCount
    #expect(calls == (isRetry ? 2 : 1))
    #expect(mac.lastCheck == lastCheck)
    await mac.pass((isRetry ? minutes(30) : hours(13) + minutes(30)) - minutes(1))
    #expect(client.callCount == calls)
    await mac.pass(minutes(1))
    try await waitWhile { client.callCount < calls + 1 }
}

@Test(
    "a menu check that gets an answer while a retry waits takes its place", .spec("UPD-01"), .timeLimit(.minutes(3)))
func menuCheckReplacesARetry() async throws {
    let mac = TestMac(checksDaily: true)
    let client = StrictClient([.failure(.unreachable), try found("1.3.0"), try found("1.3.0")])
    try mac.launch(client)
    try await waitWhile { client.callCount < 1 }
    try await mac.untilAsleep()
    await mac.pass(minutes(30))
    await mac.updates.checkNow()
    #expect(mac.updates.notice == .newest)
    try await mac.untilAsleep()
    await mac.pass(minutes(30))  // the retry would have come now
    #expect(client.callCount == 2)
    await mac.pass(hours(23) + minutes(29))
    #expect(client.callCount == 2)
    await mac.pass(minutes(1))
    try await waitWhile { client.callCount < 3 }
}

@Test(
    "a menu check that is running when the daily one is due is that check too", .spec("UPD-01"),
    .timeLimit(.minutes(3)), arguments: [UpdateFinding.nothingNewer, .failure])
func dailyCheckJoinsAMenuCheck(finding: UpdateFinding) async throws {
    let mac = TestMac(checksDaily: true, lastAnswer: hours(23))
    let client = StrictClient([try finding.answer, try found("1.3.0")])
    client.suspend()
    try mac.launch(client)
    try await mac.untilAsleep()
    let check = try await MenuCheck.start(mac.updates)
    try await waitWhile { client.callCount < 1 }
    let reads = mac.dateReads
    await mac.pass(hours(1))
    try await waitWhile { mac.dateReads == reads }  // the sleep has ended, and the model has judged
    await settle()
    #expect(client.callCount == 1)
    #expect(mac.updates.isChecking && !check.isAnswered)

    client.resume()
    try await check.finish()
    #expect(mac.updates.notice == (try finding.notice))
    // One check for both, so one schedule after it: a day after an answer, an hour after a failure.
    try await mac.untilAsleep()
    await mac.pass((finding == .failure ? minutes(60) : hours(24)) - minutes(1))
    #expect(client.callCount == 1)
    await mac.pass(minutes(1))
    try await waitWhile { client.callCount < 2 }
}

// MARK: - Switched off while a check runs (AC21)

@Test(
    "switching daily checks off while an automatic one runs drops its result", .spec("UPD-01", "UPD-02"),
    .timeLimit(.minutes(3)), arguments: LateAnswer.allCases, [true, false])
func switchedOffDuringAnAutomaticCheck(late: LateAnswer, isAnswerFirst: Bool) async throws {
    let mac = TestMac(checksDaily: true)
    let server = LateAnswers()
    try mac.launch(server)
    try await waitWhile { server.callCount < 1 }
    // The answer is on its way when the switch goes off, or even there, but not yet dealt with. It would show 1.4.0,
    // save the date, or start the hour's wait.
    if isAnswerFirst { server.answerAll(try late.answer()) }
    mac.updates.checksDaily = false
    if !isAnswerFirst { server.answerAll(try late.answer()) }
    await settle()
    #expect(mac.updates.notice == nil)
    #expect(mac.lastCheck == nil)
    for wait in [minutes(60), hours(24), hours(72)] { await mac.pass(wait) }
    #expect(server.callCount == 1)
    #expect(mac.updates.notice == nil)
    #expect(!mac.updates.checksDaily)

    try mac.launch(StrictClient())
    await mac.pass(hours(72))
}

@Test(
    "switched off in the very moment a check is due, none is made", .spec("UPD-02"), .timeLimit(.minutes(3)),
    arguments: ["the daily check", "a retry"])
func switchedOffAtTheDueMoment(due: String) async throws {
    let isRetry = due == "a retry"
    let mac = TestMac(checksDaily: true, lastAnswer: hours(isRetry ? 25 : 23))
    let client = StrictClient(isRetry ? [.failure(.unreachable)] : [])
    try mac.launch(client)
    if isRetry { try await waitWhile { client.callCount < 1 } }
    try await mac.untilAsleep()
    // The sleep has ended, and the model hasn't had its turn yet.
    mac.date += 60 * 60
    mac.clock.advance(by: minutes(60))
    mac.updates.checksDaily = false
    await mac.pass(hours(72))
    #expect(client.callCount == (isRetry ? 1 : 0))
}

@Test(
    "a person who joined that check still gets its answer, and no daily check follows", .spec("UPD-01", "UPD-02"),
    .timeLimit(.minutes(3)), arguments: UpdateFinding.allCases)
func switchedOffDuringAJoinedCheck(finding: UpdateFinding) async throws {
    let mac = TestMac(checksDaily: true)
    let client = StrictClient([try finding.answer])
    client.suspend()
    try mac.launch(client)
    try await waitWhile { client.callCount < 1 }
    let check = try await MenuCheck.start(mac.updates)
    mac.updates.checksDaily = false
    await settle()
    #expect(mac.updates.isChecking && !check.isAnswered)

    client.resume()
    try await check.finish()
    #expect(mac.updates.notice == (try finding.notice))
    #expect(mac.lastCheck == (finding == .failure ? nil : mac.date))
    for wait in [minutes(60), hours(24), hours(72)] { await mac.pass(wait) }
    #expect(client.callCount == 1)
}

@Test(
    "switched off and on again during an automatic check, a new one runs and only its answer counts",
    .spec("UPD-01", "UPD-02"), .timeLimit(.minutes(3)), arguments: LateAnswer.allCases)
func switchedOffAndOnDuringACheck(late: LateAnswer) async throws {
    let mac = TestMac(checksDaily: true)
    let server = LateAnswers()
    try mac.launch(server)
    try await waitWhile { server.callCount < 1 }
    mac.updates.checksDaily = false
    mac.updates.checksDaily = true
    try await waitWhile { server.callCount < 2 }
    server.answer(0, try late.answer())
    await settle()
    #expect(mac.updates.notice == nil)
    #expect(mac.lastCheck == nil)

    server.answerAll(try found("1.5.0"))
    try await waitUntil { mac.updates.notice != nil }
    let newer = try version("1.5.0")
    #expect(mac.updates.notice == .available(newer))
    #expect(mac.lastCheck == mac.date)
    try await mac.untilAsleep()
    await mac.pass(hours(23) + minutes(59))
    #expect(server.callCount == 2)
    await mac.pass(minutes(1))
    try await waitWhile { server.callCount < 3 }
}

// MARK: - The model's end

@Test("a sleeping model that goes away takes its sleep with it", .spec("UPD-01"), .timeLimit(.minutes(3)))
func modelEndsWithItsSleep() async throws {
    let mac = TestMac(checksDaily: true, lastAnswer: hours(1))
    try mac.launch(StrictClient())
    try await mac.untilAsleep()
    weak let model = mac.updates
    #expect(model != nil)
    mac.quit()
    #expect(model == nil)
    await settle()
    #expect(mac.clock.pendingSleepCount == 0)
    await mac.pass(hours(72))
}

@Test(
    "a running check doesn't keep the model, and is stopped when it goes away", .spec("UPD-01"),
    .timeLimit(.minutes(3)))
func modelEndsWithItsCheck() async throws {
    let mac = TestMac(checksDaily: true)
    let server = LateAnswers()
    try mac.launch(server)
    try await waitWhile { server.callCount < 1 }
    weak let model = mac.updates
    #expect(model != nil)
    mac.quit()
    #expect(model == nil)
    #expect(server.isCancelled(0))
    // An answer that arrives now belongs to nobody.
    server.answerAll(try found("1.4.0"))
    await mac.pass(hours(72))
    #expect(mac.lastCheck == nil)
    #expect(server.callCount == 1)
}

// MARK: - The tests' own preferences

@Test("preferences in memory give back what a model saves, and make no file")
func inMemoryDefaultsBehave() throws {
    let preferences = InMemoryDefaults()
    let date = Date(timeIntervalSince1970: 1_800_000_000.125)
    #expect(preferences.object(forKey: "absent") == nil)
    #expect(!preferences.bool(forKey: "absent"))
    #expect(preferences.savedKeys == [])

    preferences.set(true, forKey: "yes")
    preferences.set(false, forKey: "no")
    preferences.set(date, forKey: "date")
    #expect(preferences.bool(forKey: "yes"))
    #expect(preferences.object(forKey: "yes") as? Bool == true)
    // A saved no isn't an absent answer.
    #expect(preferences.object(forKey: "no") as? Bool == false)
    #expect(preferences.object(forKey: "date") as? Date == date)
    #expect(preferences.object(forKey: "date") as? Bool == nil)
    #expect(preferences.savedKeys == ["date", "no", "yes"])
    // Nothing reached the real preferences, not even for this process.
    #expect(InMemoryDefaults().object(forKey: "yes") == nil)
    #expect(UserDefaults(suiteName: InMemoryDefaults.suiteName)?.object(forKey: "yes") == nil)

    preferences.removeObject(forKey: "date")
    preferences.set(nil, forKey: "no")
    #expect(preferences.object(forKey: "date") == nil)
    #expect(preferences.object(forKey: "no") == nil)
    #expect(preferences.savedKeys == ["yes"])
}
