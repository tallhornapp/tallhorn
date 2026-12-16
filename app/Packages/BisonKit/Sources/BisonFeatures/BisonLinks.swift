import Foundation

/// Tallhorn's pages on its website (tallhorn.app). The Help menu, the About panel, Settings ▸ Privacy and the agents'
/// consent sheet open them.
public enum BisonLinks {
    /// Tallhorn Help: how to get started and how to reach support.
    public static let support = URL(string: "https://tallhorn.app/support")
    /// The privacy policy.
    public static let privacyPolicy = URL(string: "https://tallhorn.app/privacy")
    /// The terms of use.
    public static let termsOfUse = URL(string: "https://tallhorn.app/terms")
    /// Where the newest version can be downloaded (UPD-01). Every copy ever downloaded keeps this address; the website
    /// forwards it to the newest release.
    public static let download = URL(string: "https://tallhorn.app/download")
}
