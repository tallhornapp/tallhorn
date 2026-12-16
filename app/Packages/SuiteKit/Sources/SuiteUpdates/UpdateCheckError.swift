/// Why a check for a newer version got no answer.
///
/// It's for the log and for deciding what to do next. People only need to hear that the check failed, so no case
/// carries text to show.
public enum UpdateCheckError: Error, Sendable, Equatable {
    /// The address, or one it forwards to, isn't `https`.
    case insecureAddress
    case unreachable
    case timedOut
    /// The server answered with an HTTP status other than 200.
    case status(Int)
    case tooManyForwards
    case tooLarge
    /// The answer isn't a release: not JSON, no version, or something else where a version belongs.
    case invalid
    /// The task was cancelled. A typed throw can't carry `CancellationError`, so this stands for it; never show it as a
    /// failure.
    case cancelled
}
