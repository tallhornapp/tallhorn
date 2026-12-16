import Foundation
import Testing

/// A Release build's sandbox; the download adds a keychain group to it (`test_release.py`). Changing entitlements needs
/// review: each one widens what the app may do.
@Test("a Release build is sandboxed with exactly the approved entitlements")
func releaseEntitlements() throws {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Apps/Bison/Bison.entitlements")
    let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
    let entitlements = try #require(plist as? [String: Bool])
    #expect(
        entitlements == [
            "com.apple.security.app-sandbox": true,
            "com.apple.security.network.client": true,
            "com.apple.security.network.server": true,
            "com.apple.security.files.user-selected.read-write": true,
            "com.apple.security.files.bookmarks.app-scope": true,
        ])
    // The app has no helper, so nothing may inherit the sandbox or reach outside it.
    #expect(entitlements["com.apple.security.inherit"] == nil)
    #expect(entitlements["com.apple.security.temporary-exception.files.absolute-path.read-write"] == nil)
}

@Test("the app's Info.plist declares its App ID's URL type and its local network use")
func infoPlistDeclarations() throws {
    let app = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    let plist = try PropertyListSerialization.propertyList(
        from: Data(contentsOf: app.appending(path: "Apps/Bison/Info.plist")), format: nil)
    let info = try #require(plist as? [String: Any])
    let urlTypes = try #require(info["CFBundleURLTypes"] as? [[String: Any]])
    #expect(urlTypes.first?["CFBundleURLName"] as? String == "app.usebison")
    #expect(urlTypes.first?["CFBundleURLSchemes"] as? [String] == ["tallhorn", "bison"])
    #expect((info["NSLocalNetworkUsageDescription"] as? String)?.isEmpty == false)
    #expect(info["LSApplicationCategoryType"] as? String == "public.app-category.developer-tools")
    // The bundle ID itself comes from the project spec.
    let spec = try String(contentsOf: app.appending(path: "project.yml"), encoding: .utf8)
    #expect(spec.contains("PRODUCT_BUNDLE_IDENTIFIER: app.usebison\n"))
}
