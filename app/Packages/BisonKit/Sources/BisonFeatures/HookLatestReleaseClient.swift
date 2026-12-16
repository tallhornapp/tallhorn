import SuiteUpdates

/// The update check of a test or QA run: it answers as `BISON_LATEST_VERSION` says and contacts nobody.
nonisolated struct HookLatestReleaseClient: LatestReleaseClient {
    let hook: LatestVersionHook
    let currentVersion: AppVersion

    func latest() async throws(UpdateCheckError) -> LatestRelease {
        switch hook {
        case .version(let version, let minimumMacOS):
            return LatestRelease(version: version, minimumMacOS: minimumMacOS)
        case .current:
            return LatestRelease(version: currentVersion, minimumMacOS: nil)
        case .error:
            throw .unreachable
        case .slow:
            while !Task.isCancelled { try? await Task.sleep(for: .seconds(3_600)) }
            throw .cancelled
        }
    }
}
