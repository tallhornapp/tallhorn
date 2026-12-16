import Foundation
import MCPAppKitUI
import MCPPolicy
import SuiteTestSupport
import Testing

private func longestMarkRun(_ text: String) -> Int {
    text.unicodeScalars.reduce(into: (current: 0, longest: 0)) { run, scalar in
        run.current = scalar.properties.generalCategory == .nonspacingMark ? run.current + 1 : 0
        run.longest = max(run.longest, run.current)
    }.longest
}

@Test("the panel draws client and agent text with stacked marks capped and invisible characters shown", .spec("MCP-21"))
func panelDrawsDisplayText() async {
    let marks = String(repeating: "\u{0301}\u{0316}", count: 250)
    let request = ConfirmationRequest(
        title: "Allow C\(marks)laude to delete 3 documents?", summary: "Writer · shop.u\(marks)sers",
        detail: "db.getCollection(\"\u{202E}sresu\").deleteMany({ a: 1 })", subject: "Writer",
        location: "shop.u\(marks)sers", impact: "About 3 documents")
    let principal = Principal(clientName: "C\(marks)laude", clientVersion: "1\(marks)", transport: "http")
    let model = ApprovalPanelModel(request: request, principal: principal) { _ in }
    for text in [model.request.title, model.request.summary, model.request.location ?? "", model.clientName] {
        #expect(longestMarkRun(text) <= 3, "\(text.unicodeScalars.count) scalars")
    }
    #expect(model.request.detail == "db.getCollection(\"‹U+202E›sresu\").deleteMany({ a: 1 })")

    // The notification, the second channel, draws the same safe text.
    let host = FakeHost()
    let presenter = ApprovalPanelPresenter(
        configuration: ApprovalPanelConfiguration(armingDelay: .zero), host: host, clock: TestClock())
    async let answer = presenter.present(request, principal: principal)
    await host.waitForShown(1)
    #expect(longestMarkRun(host.shown[0].request.title) <= 3)
    host.shown[0].choose(.deny)
    #expect(await answer == .deny)
}
