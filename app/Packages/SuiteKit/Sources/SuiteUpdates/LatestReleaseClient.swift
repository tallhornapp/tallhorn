/// Asks which version of the app is the newest.
public protocol LatestReleaseClient: Sendable {
    /// One check. Throws `.cancelled` when the calling task is cancelled.
    func latest() async throws(UpdateCheckError) -> LatestRelease
}
