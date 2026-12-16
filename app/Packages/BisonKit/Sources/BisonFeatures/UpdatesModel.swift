import Foundation
import Observation
import SuiteUpdates

/// Tells the person when a newer Tallhorn is out and opens its page (UPD-01). It never installs anything, and makes no
/// request by itself before the person agrees to daily checks (UPD-02).
///
/// It exists only in a build whose Info.plist names the address to ask (UPD-03); see `AppEnvironment.updates`.
@Observable
public final class UpdatesModel {
    /// What the strip in the main window says. It says one thing at a time.
    public enum Notice: Equatable {
        /// Whether to check once a day. Only `answer(checkDaily:)` closes it.
        case question
        /// The check the person asked for is taking a moment. `cancelCheck()` stops it.
        case checking
        /// A newer version, which runs on this Mac.
        case available(AppVersion)
        /// No published version is newer than this copy.
        case newest
        /// A newer version, which needs a newer macOS than this Mac's.
        case needsNewerSystem(AppVersion, minimum: AppVersion)
        /// The check got no answer. The cause is only in the log: it wouldn't help the person.
        case failed
    }

    private enum Key {
        static let hasLaunched = "updates.hasLaunched"
        /// Absent until the question is answered.
        static let checksDaily = "updates.checksDaily"
        /// When a check last got an answer, whoever asked for it.
        static let lastCheck = "updates.lastCheck"
    }

    private static let secondsBetweenChecks: TimeInterval = 24 * 60 * 60
    private static let waitAfterFailure: Duration = .seconds(60 * 60)
    /// How long the person waits before the strip says that it's checking. A faster answer comes without it.
    private static let quietWait: Duration = .milliseconds(300)

    let client: any LatestReleaseClient
    /// The version of this copy of the app.
    public let currentVersion: AppVersion
    let systemVersion: AppVersion
    let defaults: UserDefaults
    let now: () -> Date
    let clock: any Clock<Duration>
    let open: (URL) -> Void

    /// What a check had to say, until it's closed.
    private var finding: Notice?
    /// Whether this launch asks about daily checks, and has no answer yet.
    private var isAsking = false
    /// The person's answer about daily checks. Nil until there is one.
    private var dailyChoice: Bool?
    /// Whether the person is waiting for the answer of a check they asked for.
    public private(set) var isChecking = false
    /// Whether they have waited long enough for the strip to say so.
    private var saysChecking = false
    /// Sleeps until then. There is none while the person isn't waiting.
    @ObservationIgnored private var quiet: Task<Void, Never>?
    /// Whether the schedule is waiting for the running check. Both can be: a check is shared, not repeated.
    @ObservationIgnored private var isAutomatic = false
    /// The one check that is running. Everyone who wants an answer meanwhile waits for this one.
    @ObservationIgnored private var check: Task<Void, Never>?
    /// Sleeps until the next automatic check. There is none while daily checks are off.
    @ObservationIgnored private var schedule: Task<Void, Never>?

    /// - Parameters:
    ///   - systemVersion: this Mac's macOS, to compare with the one a newer version needs.
    ///   - clock: waits for the next check, and until a check has taken long enough to say so. The continuous clock counts
    ///     the time the Mac sleeps.
    ///   - open: opens a web page in the browser.
    public init(
        client: any LatestReleaseClient, currentVersion: AppVersion, systemVersion: AppVersion, defaults: UserDefaults,
        now: @escaping () -> Date = Date.init, clock: any Clock<Duration> = ContinuousClock(),
        open: @escaping (URL) -> Void
    ) {
        self.client = client
        self.currentVersion = currentVersion
        self.systemVersion = systemVersion
        self.defaults = defaults
        self.now = now
        self.clock = clock
        self.open = open
        dailyChoice = defaults.object(forKey: Key.checksDaily) as? Bool
    }

    deinit {
        check?.cancel()
        schedule?.cancel()
        quiet?.cancel()
    }

    /// Nil while there is nothing to say. The last thing said stays during a check, until the person has waited 300 ms
    /// for it. What a check found stands in front of the question, which is back once that is closed.
    public var notice: Notice? { saysChecking ? .checking : finding ?? (isAsking ? .question : nil) }

    // MARK: - Daily checks

    /// Starts this launch's schedule; call it once. Without an answer about daily checks it only asks for one, and not
    /// in the very first launch.
    public func start() {
        let isFirstLaunch = !defaults.bool(forKey: Key.hasLaunched)
        if isFirstLaunch { defaults.set(true, forKey: Key.hasLaunched) }
        switch dailyChoice {
        case nil: isAsking = !isFirstLaunch
        case true?: checkWhenDue()
        case false?: break
        }
    }

    /// Whether the person agreed to daily checks. Setting it answers the question.
    public var checksDaily: Bool {
        get { dailyChoice ?? false }
        set { answer(checkDaily: newValue) }
    }

    /// Answers the question for good. Agreeing checks at once, however recent the last check is. Giving the answer that
    /// already stands does nothing, so a second click doesn't check twice.
    public func answer(checkDaily: Bool) {
        guard checkDaily != dailyChoice else { return }
        dailyChoice = checkDaily
        defaults.set(checkDaily, forKey: Key.checksDaily)
        isAsking = false
        if checkDaily { checkAutomatically() } else { stopAutomaticChecks() }
    }

    // MARK: - The menu check and the strip

    /// Check for Updates…: says what it finds, whatever that is. Returns once it's said, or the check was cancelled.
    public func checkNow() async {
        // Someone who asks again meanwhile has been waiting since the first time.
        if !isChecking {
            isChecking = true
            quiet = wake(after: Self.quietWait) { $0.saysChecking = true }
        }
        let running = check ?? startCheck()
        check = running
        await running.value
    }

    /// Stops the check's request and closes the strip. Whatever the check still answers is dropped. For the schedule,
    /// if it was waiting too, the check failed.
    public func cancelCheck() {
        check?.cancel()
        check = nil
        endWait()
        finding = nil
        if isAutomatic { retryLater() }
    }

    /// The person waits no longer: the answer is there, or they cancelled.
    private func endWait() {
        isChecking = false
        saysChecking = false
        quiet?.cancel()
        quiet = nil
    }

    public func tryAgain() async { await checkNow() }

    /// Closes the strip until another check finds the version again.
    public func later() { finding = nil }

    /// Opens the page the newest version is downloaded from, and closes the strip.
    public func download() {
        if let page = BisonLinks.download { open(page) }
        finding = nil
    }

    public func dismiss() { finding = nil }

    // MARK: - The schedule

    /// Nil when a check is due: none got an answer yet, the last answer is a day old, or it's in the future because the
    /// Mac's clock was set back.
    private var secondsUntilDue: TimeInterval? {
        guard let lastCheck = defaults.object(forKey: Key.lastCheck) as? Date else { return nil }
        let age = now().timeIntervalSince(lastCheck)
        return (0..<Self.secondsBetweenChecks).contains(age) ? Self.secondsBetweenChecks - age : nil
    }

    private func checkWhenDue() {
        if let secondsUntilDue {
            sleep(for: .seconds(secondsUntilDue)) { $0.checkWhenDue() }
        } else {
            checkAutomatically()
        }
    }

    private func checkAutomatically() {
        isAutomatic = true
        check = check ?? startCheck()
    }

    /// The last answer may be less than a day old here, when the check that failed ran because the person agreed to
    /// daily checks. The retry doesn't wait for that day to pass.
    private func retryLater() {
        isAutomatic = false
        sleep(for: Self.waitAfterFailure) { $0.checkAutomatically() }
    }

    /// A check the person also asked for goes on, and they get its answer.
    private func stopAutomaticChecks() {
        schedule?.cancel()
        schedule = nil
        if isAutomatic, !isChecking {
            check?.cancel()
            check = nil
        }
        isAutomatic = false
    }

    /// Takes the place of the schedule's sleep before it.
    private func sleep(for duration: Duration, then act: @escaping (UpdatesModel) -> Void) {
        schedule?.cancel()
        schedule = wake(after: duration, act)
    }

    /// Sleeps on the clock, then acts. Like a check, the sleep doesn't keep the model, which ends both when it goes.
    private func wake(after duration: Duration, _ act: @escaping (UpdatesModel) -> Void) -> Task<Void, Never> {
        Task { [weak self, clock] in
            do { try await clock.sleep(for: duration) } catch { return }
            // It can also be stopped after the time has passed, before its turn on the main actor.
            guard let self, !Task.isCancelled else { return }
            act(self)
        }
    }

    // MARK: - One check

    private func startCheck() -> Task<Void, Never> {
        Task { [weak self, client] in
            let answer: Result<LatestRelease, UpdateCheckError>
            do throws(UpdateCheckError) {
                answer = .success(try await client.latest())
            } catch {
                answer = .failure(error)
            }
            // Nobody waits for a stopped check any more, and `check` may already be another one.
            guard !Task.isCancelled else { return }
            self?.finish(answer)
        }
    }

    private func finish(_ answer: Result<LatestRelease, UpdateCheckError>) {
        let wasAskedFor = isChecking
        let wasAutomatic = isAutomatic
        check = nil
        endWait()
        isAutomatic = false
        switch answer {
        case .success(let release):
            defaults.set(now(), forKey: Key.lastCheck)
            let found = notice(for: release)
            if wasAskedFor {
                finding = found
            } else if case .available = found {
                // Nobody waits for this one, so it speaks only of a version the person can use.
                finding = found
            } else if finding != found {
                // What a strip left open still says isn't true any more: a withdrawn version, or a failure.
                finding = nil
            }
            if checksDaily { sleep(for: .seconds(Self.secondsBetweenChecks)) { $0.checkWhenDue() } }
        case .failure(let error):
            if wasAskedFor { finding = error == .cancelled ? nil : .failed }
            if wasAutomatic { retryLater() }
        }
    }

    private func notice(for release: LatestRelease) -> Notice {
        guard release.version > currentVersion else { return .newest }
        if let minimum = release.minimumMacOS, minimum > systemVersion {
            return .needsNewerSystem(release.version, minimum: minimum)
        }
        return .available(release.version)
    }
}
