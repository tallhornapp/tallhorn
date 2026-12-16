import Foundation
import Testing

extension Tag {
    /// Needs a real external system (mongod, Keychain, sockets, file system). Runs in the integration suite.
    @Tag public static var integration: Tag
    /// Renders views and compares against recorded images.
    @Tag public static var snapshot: Tag
    /// Takes more than a couple of seconds; excluded from the fast inner loop.
    @Tag public static var slow: Tag
    /// Needs a local sshd (nightly only).
    @Tag public static var ssh: Tag
}

/// Links a test to a requirement in `docs/SPEC.md`, e.g. `@Test(.spec("EDT-03"))`.
///
/// `scripts/spec-coverage.sh` scans for these to report requirements that have no tests.
/// The trait has no runtime behaviour.
public struct SpecTrait: TestTrait, SuiteTrait {
    public let requirementIDs: [String]
    public var isRecursive: Bool { true }
}

extension Trait where Self == SpecTrait {
    /// Associates the test or suite with one or more SPEC requirement IDs.
    public static func spec(_ ids: String...) -> Self {
        SpecTrait(requirementIDs: ids)
    }
}

/// Whether integration tests (real servers, sockets, Keychain) should run in this process.
/// They run when `SUITE_INTEGRATION=1`; under xcodebuild, pass `TEST_RUNNER_SUITE_INTEGRATION=1`.
public enum TestEnvironment {
    /// The environment variable that turns integration tests on (`1`). Shared by every app in the suite.
    public static let integrationVariable = "SUITE_INTEGRATION"

    public static func integrationEnabled(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool
    {
        environment[integrationVariable] == "1"
    }
}

extension Trait where Self == ConditionTrait {
    /// Runs the test only when integration tests are enabled. Pair with `.tags(.integration)`.
    public static var integrationOnly: Self {
        .enabled(
            if: TestEnvironment.integrationEnabled(),
            "integration tests are disabled; set \(TestEnvironment.integrationVariable)=1 to run them")
    }
}
