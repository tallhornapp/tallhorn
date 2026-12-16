import Foundation
import SuiteTestSupport
import Testing

@testable import BisonFeatures

@MainActor
@Test("Help opens Tallhorn's support page, privacy policy and terms on its website, over HTTPS")
func bisonLinks() throws {
    let support = try #require(BisonLinks.support)
    let privacy = try #require(BisonLinks.privacyPolicy)
    let terms = try #require(BisonLinks.termsOfUse)
    #expect(support.absoluteString == "https://tallhorn.app/support")
    #expect(privacy.absoluteString == "https://tallhorn.app/privacy")
    #expect(terms.absoluteString == "https://tallhorn.app/terms")
}

// Every copy ever downloaded keeps this address, so it can't change later.
@MainActor
@Test("the newest version's page is exactly tallhorn.app/download", .spec("UPD-01"))
func downloadLink() {
    #expect(BisonLinks.download?.absoluteString == "https://tallhorn.app/download")
}
