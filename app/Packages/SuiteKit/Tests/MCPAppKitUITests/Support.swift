import AppKit
import Foundation
import MCPAppKitUI
import MCPPolicy

/// Records what the presenter shows instead of opening windows; tests answer through the model.
final class FakeHost: ApprovalPanelHost {
    private(set) var shown: [ApprovalPanelModel] = []
    private(set) var dismissCount = 0
    private(set) var isVisible = false

    func show(_ model: ApprovalPanelModel) {
        shown.append(model)
        isVisible = true
    }

    func dismiss() {
        dismissCount += 1
        isVisible = false
    }

    func waitForShown(_ count: Int) async {
        while shown.count < count { await Task.yield() }
    }
}

/// An in-memory notification center.
final class FakeCenter: UserNotificationCenter {
    var authorized = true
    var failAdds = false
    private(set) var categories: [NotificationCategory] = []
    private(set) var added: [UserNotification] = []
    private(set) var removed: [String] = []
    /// Suspends `add` until the test calls `finishAdd()`.
    var holdAdds = false
    private var heldAdds: [CheckedContinuation<Void, Never>] = []

    struct AddFailed: Error {}

    func requestAuthorization() async -> Bool { authorized }
    func setCategories(_ categories: [NotificationCategory]) { self.categories = categories }

    func add(_ notification: UserNotification) async throws {
        if holdAdds { await withCheckedContinuation { heldAdds.append($0) } }
        if failAdds { throw AddFailed() }
        added.append(notification)
    }

    func remove(identifiers: [String]) { removed += identifiers }

    var heldAddCount: Int { heldAdds.count }

    func finishAdd() {
        heldAdds.removeFirst().resume()
    }
}

let unverifiedClient = Principal(clientName: "Claude Code", clientVersion: "2.1", transport: "http")
let verifiedClient = Principal(clientName: "Helper", transport: "stdio", verifiedIdentity: "TEAM.helper")

let deleteRequest = ConfirmationRequest(
    title: "Allow Claude Code to delete 12 documents?",
    summary: "The agent wants to delete documents that match a filter. This can’t be undone.",
    detail: """
        db.getCollection("orders").deleteMany({
          "status": "cancelled",
          "createdAt": { "$lt": ISODate("2026-01-01T00:00:00Z") }
        })
        """,
    subject: "Orders Cluster", subjectTag: .init("Production", tone: .critical), location: "shop.orders",
    impact: "About 12 documents", isDestructive: true)

let insertRequest = ConfirmationRequest(
    title: "Allow Claude Code to insert 3 documents?", summary: "dev · app.logs", detail: "insertMany([…])",
    grantScope: "insert:dev", grantOptions: [.timed(.seconds(15 * 60)), .session], subject: "Local Dev",
    subjectTag: .init("Development", tone: .positive), location: "app.logs", impact: "3 new documents")
