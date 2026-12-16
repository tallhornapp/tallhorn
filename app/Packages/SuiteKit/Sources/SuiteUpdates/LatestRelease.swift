import Foundation

/// The newest version of an app, as its website's small JSON file names it:
/// `{"minimumMacOS":"15.0","version":"1.4.0"}`.
///
/// The file comes from the network, so it's all or nothing: one member that isn't what it should be refuses the whole
/// file, and only parsed versions ever leave it.
public struct LatestRelease: Sendable, Equatable {
    public let version: AppVersion
    /// The oldest macOS this version runs on. Nil when the file doesn't say.
    public let minimumMacOS: AppVersion?

    public init(version: AppVersion, minimumMacOS: AppVersion?) {
        self.version = version
        self.minimumMacOS = minimumMacOS
    }

    /// Reads the file. Members it doesn't know are ignored, so a later file can say more. Throws `.invalid` for
    /// anything that isn't a release.
    public init(json: Data) throws(UpdateCheckError) {
        guard let file = try? JSONDecoder().decode(File.self, from: json), let version = AppVersion(file.version) else {
            throw .invalid
        }
        self.version = version
        if let text = file.minimumMacOS {
            guard let minimum = AppVersion(text) else { throw .invalid }
            minimumMacOS = minimum
        } else {
            minimumMacOS = nil
        }
    }

    /// The file's members before they're checked. Versions are strings: the number 1.10 would read as 1.1.
    private struct File: Decodable {
        let version: String
        let minimumMacOS: String?
    }
}
