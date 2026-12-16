import BisonFeatures
import BisonTestSupport
import Foundation
import SuiteTestSupport
import SuiteUpdates
import Synchronization
import Testing

// What the tests of `UpdatesModel` share. 1.3.0 is the running version, as in the examples of
// UPD-01…03 in docs/SPEC.md, and the Mac has macOS 27.2.

func version(_ text: String) throws -> AppVersion { try #require(AppVersion(text)) }

func found(_ text: String, needing macOS: String? = nil) throws -> UpdateAnswer {
    .success(LatestRelease(version: try version(text), minimumMacOS: try macOS.map(version)))
}

/// What a check can come back with, and what the strip then says to someone who asked.
enum UpdateFinding: CaseIterable {
    case newer, nothingNewer, needsNewerSystem, failure

    var answer: UpdateAnswer {
        get throws {
            switch self {
            case .newer: try found("1.4.0")
            case .nothingNewer: try found("1.3.0")
            case .needsNewerSystem: try found("2.0.0", needing: "28.0")
            case .failure: .failure(.unreachable)
            }
        }
    }

    var notice: UpdatesModel.Notice {
        get throws {
            switch self {
            case .newer: .available(try version("1.4.0"))
            case .nothingNewer: .newest
            case .needsNewerSystem: .needsNewerSystem(try version("2.0.0"), minimum: try version("28.0"))
            case .failure: .failed
            }
        }
    }
}

/// Someone who chose Check for Updates… and is waiting for the answer.
final class MenuCheck {
    private var isStarted = false
    private(set) var isAnswered = false

    /// Returns once the model knows about the check: it's running, or waiting for the one that is. `isTryingAgain` is
    /// for someone who presses Try Again instead.
    static func start(_ model: UpdatesModel, isTryingAgain: Bool = false) async throws -> MenuCheck {
        let check = MenuCheck()
        Task {
            check.isStarted = true
            if isTryingAgain { await model.tryAgain() } else { await model.checkNow() }
            check.isAnswered = true
        }
        try await waitWhile { !check.isStarted }
        return check
    }

    func finish() async throws { try await waitWhile { !isAnswered } }
}

/// What can still arrive from a check that was stopped.
enum LateAnswer: CaseIterable {
    case newerVersion, failure, cancelled

    func answer() throws -> UpdateAnswer {
        switch self {
        case .newerVersion: try found("1.4.0")
        case .failure: .failure(.unreachable)
        case .cancelled: .failure(.cancelled)
        }
    }
}

/// A server whose answers come when the test says, also to a check that was cancelled: an answer can already be on its
/// way then. `FakeLatestReleaseClient` is the one that stops at once.
nonisolated final class LateAnswers: LatestReleaseClient {
    private struct Call {
        var isCancelled = false
        var waiting: CheckedContinuation<UpdateAnswer, Never>?
    }
    private struct State {
        var calls: [Call] = []
        /// Given to every call from now on.
        var standing: UpdateAnswer?
    }
    private let state = Mutex(State())

    var callCount: Int { state.withLock { $0.calls.count } }
    func isCancelled(_ call: Int) -> Bool { state.withLock { $0.calls[call].isCancelled } }

    /// Answers one call, counted from 0.
    func answer(_ call: Int, _ answer: UpdateAnswer) {
        state.withLock { state in
            defer { state.calls[call].waiting = nil }
            return state.calls[call].waiting
        }?.resume(returning: answer)
    }

    /// Answers the calls still waiting and all that follow, so that one too many is counted instead of left hanging.
    func answerAll(_ answer: UpdateAnswer) {
        let waiting = state.withLock { state in
            state.standing = answer
            return state.calls.indices.filter { state.calls[$0].waiting != nil }
        }
        for call in waiting { self.answer(call, answer) }
    }

    func latest() async throws(UpdateCheckError) -> LatestRelease {
        let call = Mutex<Int?>(nil)
        let answer = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<UpdateAnswer, Never>) in
                let standing = state.withLock { state -> UpdateAnswer? in
                    call.withLock { $0 = state.calls.count }
                    state.calls.append(Call(waiting: state.standing == nil ? continuation : nil))
                    return state.standing
                }
                if let standing { continuation.resume(returning: standing) }
            }
        } onCancel: {
            state.withLock { state in
                if let call = call.withLock({ $0 }) { state.calls[call].isCancelled = true }
            }
        }
        return try answer.get()
    }
}

/// Gives everything that could run its turn, on the main actor and off it, where clocks and clients wait: several times
/// what a request that mustn't be made needs to be made and answered.
func settle() async {
    @concurrent func elsewhere() async {}
    for _ in 1...20 {
        await elsewhere()
        await Task.yield()
    }
}

func minutes(_ count: Int) -> Duration { .seconds(count * 60) }
func hours(_ count: Int) -> Duration { minutes(count * 60) }

/// A Mac on which launches follow each other: the preferences stay, and time passes only when the test says. Its date,
/// which the person can set, and the clock, which they can't, are two things, as they are for the model.
final class TestMac {
    /// The date, and how often the model looked at it: that's how a test knows a sleep has ended and been acted on.
    private final class Calendar {
        var date = Date(timeIntervalSince1970: 1_800_000_000)
        var reads = 0
    }

    let preferences = InMemoryDefaults()
    let clock = TestClock()
    private let calendar = Calendar()
    private var running: UpdatesModel?

    /// - Parameters:
    ///   - launchedBefore: whether a first launch is behind it, so that the next one may ask the question.
    ///   - checksDaily: the answer saved in an earlier launch.
    ///   - lastAnswer: how long ago a check last got an answer. Negative is in the future.
    init(launchedBefore: Bool = false, checksDaily: Bool? = nil, lastAnswer: Duration? = nil) {
        if launchedBefore || checksDaily != nil { preferences.set(true, forKey: "updates.hasLaunched") }
        if let checksDaily { preferences.set(checksDaily, forKey: "updates.checksDaily") }
        if let lastAnswer { preferences.set(date - lastAnswer / .seconds(1), forKey: "updates.lastCheck") }
    }

    /// The model of the launch that is running. Tests that launch twice keep no reference of their own, or the first
    /// launch would go on beside the second.
    var updates: UpdatesModel { running! }
    var date: Date {
        get { calendar.date }
        set { calendar.date = newValue }
    }
    var dateReads: Int { calendar.reads }
    /// When a check last got an answer, as it's saved.
    var lastCheck: Date? { preferences.object(forKey: "updates.lastCheck") as? Date }
    /// The saved answer to the question.
    var savedChoice: Bool? { preferences.object(forKey: "updates.checksDaily") as? Bool }

    /// Quits the copy that is running, and launches the app again.
    @discardableResult
    func launch(
        _ client: any LatestReleaseClient,
        open: @escaping (URL) -> Void = { Issue.record("a browser was opened at \($0)") }
    ) throws -> UpdatesModel {
        quit()
        let updates = UpdatesModel(
            client: client, currentVersion: try version("1.3.0"), systemVersion: try version("27.2"),
            defaults: preferences,
            now: { [calendar] in
                calendar.reads += 1
                return calendar.date
            }, clock: clock, open: open)
        running = updates
        updates.start()
        return updates
    }

    func quit() { running = nil }

    /// Time passes, by the date and on the clock, and what that wakes gets its turn.
    func pass(_ duration: Duration) async {
        await settle()
        date += duration / .seconds(1)
        clock.advance(by: duration)
        await settle()
    }

    /// Waits until the model sleeps on the clock. Time that passes before that wouldn't count for it.
    ///
    /// It sleeps until its next automatic check and, while someone waits for a menu check, until their 300 ms are over.
    /// Where both can be, `sleeps` says whether the test needs the two.
    func untilAsleep(sleeps: Int = 1) async throws { try await waitWhile { clock.pendingSleepCount < sleeps } }
}
