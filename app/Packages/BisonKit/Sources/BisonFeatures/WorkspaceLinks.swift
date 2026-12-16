import BisonDomain
import Foundation
import SuiteCore

/// A prefill link the user must confirm before Bison fills in a query or pipeline (MCP-15). Nothing ever runs.
public struct PendingLink: Identifiable, Hashable, Sendable {
    public let id = UUID()
    public let link: BisonURL
    /// The connection and namespace, as the user knows them.
    public let destination: String
    /// The text that would be filled in.
    public let text: String
    /// The text mentions `$where`, `$function` or `$accumulator` (JavaScript that runs on the server).
    public let mentionsServerSideJavaScript: Bool

    public init(link: BisonURL, destination: String, text: String, mentionsServerSideJavaScript: Bool) {
        self.link = link
        self.destination = destination
        self.text = text
        self.mentionsServerSideJavaScript = mentionsServerSideJavaScript
    }
}

/// `tallhorn://` links (MCP-15): `open` and `tab` navigate at once; `query` and `pipeline` prefill after confirmation.
extension WorkspaceModel {
    public func open(_ url: URL) async {
        let link: BisonURL
        do {
            link = try BisonURL(url: url)
        } catch {
            problem = Problem(
                title: String(
                    localized: "workspaceLinks.cantOpenThisBison", defaultValue: "Can't open this Tallhorn link"),
                message: error.message,
                recoverySuggestion: error.recoverySuggestion)
            return
        }
        await open(link)
    }

    public func open(_ link: BisonURL) async {
        switch link {
        case .open(let location):
            guard let node = linkedConnection(location.connectionID) else { return }
            // Any app on the Mac can open a link: what it selects and connects is on its behalf, and never asks the
            // user about an SSH server's key (CONN-16).
            ConnectInitiator.$current.withValue(.link) {
                switch (location.database, location.collection) {
                case (let database?, let collection?):
                    selection = .collection(node.id, database: database, name: collection)
                case (let database?, nil):
                    selection = .database(node.id, database)
                default:
                    selection = .connection(node.id)
                }
            }
            await connect(node.id, initiator: .link)
        case .focusTab(let id):
            guard tabs.contains(where: { $0.id == id }) else {
                problem = Problem(
                    title: String(localized: "workspaceLinks.thatTabIsClosed", defaultValue: "That tab is closed"),
                    message: String(
                        localized: "workspaceLinks.theLinkPointsTo",
                        defaultValue: "The link points to a tab that isn't open any more."))
                return
            }
            activate(id)
        case .prefillQuery(let prefill):
            // One prefill at a time: a second link must not swap the text under the user's cursor.
            guard pendingLink == nil, let node = linkedConnection(prefill.namespace.connectionID) else { return }
            let text = QueryField.allCases.compactMap { field in
                prefill.draft[field].isEmpty ? nil : "\(field.rawValue): \(prefill.draft[field])"
            }
            pendingLink = PendingLink(
                link: link, destination: destination(node, prefill.namespace), text: text.joined(separator: "\n"),
                mentionsServerSideJavaScript: prefill.mentionsServerSideJavaScript)
        case .prefillPipeline(let prefill):
            guard pendingLink == nil, let node = linkedConnection(prefill.namespace.connectionID) else { return }
            pendingLink = PendingLink(
                link: link, destination: destination(node, prefill.namespace), text: prefill.pipeline,
                mentionsServerSideJavaScript: prefill.mentionsServerSideJavaScript)
        }
    }

    /// Fills in the confirmed query or pipeline. It is never run; the user runs it.
    public func confirmPendingLink() async {
        guard let pending = pendingLink else { return }
        pendingLink = nil
        switch pending.link {
        case .prefillQuery(let prefill):
            guard let tab = await openLinkedTab(prefill.namespace, section: .documents) else { return }
            documents(for: tab)?.draft = prefill.draft
        case .prefillPipeline(let prefill):
            guard let tab = await openLinkedTab(prefill.namespace, section: .aggregation) else { return }
            _ = aggregation(for: tab)?.open(pipelineText: prefill.pipeline, runsPreviews: false)
        case .open, .focusTab:
            break
        }
    }

    public func cancelPendingLink() { pendingLink = nil }

    private func linkedConnection(_ id: UUID) -> ConnectionNode? {
        if let node = node(id) { return node }
        problem = Problem(
            title: String(localized: "workspaceLinks.unknownConnection", defaultValue: "Unknown connection"),
            message: String(
                localized: "workspaceLinks.theLinkNamesA",
                defaultValue: "The link names a connection that isn't in Tallhorn."))
        return nil
    }

    private func destination(_ node: ConnectionNode, _ namespace: BisonNamespace) -> String {
        "\(node.profile.name) · \(namespace.database).\(namespace.collection)"
    }

    /// The tab for the link's namespace. It's identified before connecting, so switching tabs while the connection
    /// opens can't send the prefill into a different tab (or connection) than the one the user confirmed.
    ///
    /// The user confirmed the text, not the link: what it selects and connects is still on the link's behalf, so it
    /// never asks about an SSH server's key (CONN-16).
    private func openLinkedTab(_ namespace: BisonNamespace, section: CollectionSection) async -> WorkspaceTab? {
        ConnectInitiator.$current.withValue(.link) {
            selection = .collection(namespace.connectionID, database: namespace.database, name: namespace.collection)
        }
        guard let tabID = activeTabID else { return nil }
        await connect(namespace.connectionID, initiator: .link)
        guard tabs.contains(where: { $0.id == tabID }) else { return nil }
        setSection(section, for: tabID)
        return tabs.first { $0.id == tabID }
    }
}
