import AppKit
import MCPAppKitUI
import MCPPolicy
import SnapshotTesting
import SuiteTestSupport
import SwiftUI
import Testing

/// A stand-in for the app icon so snapshots don't depend on the test runner's icon.
private let icon: NSImage = {
    let configuration = NSImage.SymbolConfiguration(pointSize: 40, weight: .regular)
        .applying(.init(hierarchicalColor: .systemBlue))
    return NSImage(systemSymbolName: "server.rack", accessibilityDescription: nil)?
        .withSymbolConfiguration(configuration) ?? NSImage()
}()

private let bisonLikeConfiguration = ApprovalPanelConfiguration(
    windowTitle: "Agent Request", subjectLabel: "Connection", locationLabel: "Namespace", impactLabel: "Affected")

@MainActor
private func assertPanelSnapshot(
    _ request: ConfirmationRequest, principal: Principal, appearance: SnapshotAppearance, name: String,
    fileID: StaticString = #fileID, filePath: StaticString = #filePath, testName: String = #function,
    line: UInt = #line, column: UInt = #column
) {
    let model = ApprovalPanelModel(request: request, principal: principal, configuration: bisonLikeConfiguration) {
        _ in
    }
    // The material card (macOS 15's look): Liquid Glass draws blank offscreen.
    let view = ApprovalPanelView(model: model, icon: icon, chrome: .material)
    let height = NSHostingView(rootView: view).fittingSize.height
    assertHostedSnapshot(
        of: view, size: CGSize(width: ApprovalPanelView.width, height: height), appearance: appearance,
        as: .image(perceptualPrecision: 0.98), named: "\(name)-\(appearance.rawValue)", fileID: fileID,
        filePath: filePath, testName: testName, line: line, column: column)
}

@MainActor
@Test("destructive request on production", .tags(.snapshot), .spec("MCP-21"), arguments: SnapshotAppearance.allCases)
func approvalPanelDestructive(appearance: SnapshotAppearance) {
    assertPanelSnapshot(deleteRequest, principal: unverifiedClient, appearance: appearance, name: "delete")
}

@MainActor
@Test("insert with grant options", .tags(.snapshot), .spec("MCP-21"), arguments: SnapshotAppearance.allCases)
func approvalPanelWithGrants(appearance: SnapshotAppearance) {
    assertPanelSnapshot(insertRequest, principal: verifiedClient, appearance: appearance, name: "insert")
}

@MainActor
@Test("minimal request without structured context", .tags(.snapshot))
func approvalPanelMinimal() {
    let request = ConfirmationRequest(
        title: "Allow Claude Code to run queries on “Orders Cluster”?",
        summary: "Allowing covers the rest of this client’s session.")
    assertPanelSnapshot(request, principal: unverifiedClient, appearance: .light, name: "minimal")
}

@MainActor
@Test("a long operation scrolls inside a fixed-height box", .tags(.snapshot))
func approvalPanelLongOperation() {
    let pipeline = (1...30).map { #"  { "$match": { "stage": \#($0) } },"# }.joined(separator: "\n")
    let request = ConfirmationRequest(
        title: "Allow Claude Code to update 4,210 documents?", summary: "Runs an update with a long pipeline.",
        detail: "db.orders.updateMany({}, [\n\(pipeline)\n])", subject: "Staging",
        subjectTag: .init("Staging", tone: .caution), impact: "About 4,210 documents")
    assertPanelSnapshot(request, principal: unverifiedClient, appearance: .dark, name: "long")
}
