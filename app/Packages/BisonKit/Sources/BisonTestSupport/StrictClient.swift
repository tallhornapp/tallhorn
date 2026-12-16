import SuiteTestSupport
import SuiteUpdates
import Testing

/// What a check for a newer version can come back with.
public typealias UpdateAnswer = Result<LatestRelease, UpdateCheckError>

/// A `LatestReleaseClient` that answers from a script, like `FakeLatestReleaseClient`, and records an issue for each
/// request past its end: one that nobody may make. With no script, that's every request.
public final class StrictClient: LatestReleaseClient {
    private let fake: FakeLatestReleaseClient
    private let allowed: Int

    public init(_ answers: [UpdateAnswer] = []) {
        fake = FakeLatestReleaseClient(answers)
        allowed = answers.count
    }

    public var callCount: Int { fake.callCount }
    public func suspend() { fake.suspend() }
    public func resume() { fake.resume() }

    public func latest() async throws(UpdateCheckError) -> LatestRelease {
        if fake.callCount >= allowed { Issue.record("request \(fake.callCount + 1), and only \(allowed) may be made") }
        return try await fake.latest()
    }
}
