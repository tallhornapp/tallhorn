import BisonAXID
import BisonDomain
import BisonFeatures
import SuiteDesign
import SwiftUI

/// A collection's Documents, Aggregation or Indexes section, chosen in the sidebar under the collection.
struct CollectionView: View {
    let workspace: WorkspaceModel
    let tab: WorkspaceTab
    let documents: DocumentsModel

    // Each view is identified by its model: Refresh replaces the models, and a view's own state (built grid, tasks
    // that load on appear) belongs to the model it was built for.
    @ViewBuilder var body: some View {
        switch tab.section {
        case .documents:
            DocumentsView(
                model: documents, history: workspace.historyModel(for: tab), columnLayoutKey: Self.columnLayoutKey(tab)
            )
            .id(ObjectIdentifier(documents))
        case .aggregation:
            if let aggregation = workspace.aggregation(for: tab) {
                AggregationView(model: aggregation).id(ObjectIdentifier(aggregation))
            } else {
                notConnected
            }
        case .indexes:
            if let indexes = workspace.indexes(for: tab) {
                IndexesView(model: indexes).id(ObjectIdentifier(indexes))
            } else {
                notConnected
            }
        }
    }

    /// The grid's column layout is kept per connection and collection (DOC-01).
    static func columnLayoutKey(_ tab: WorkspaceTab) -> String {
        "documents.\(tab.connectionID.uuidString).\(tab.namespace.database).\(tab.namespace.collection)"
    }

    private var notConnected: some View {
        ContentUnavailableView(
            tab.section.title, systemImage: tab.section.symbolName,
            description: Text(notConnectedMessage))
    }

    private var notConnectedMessage: String {
        switch tab.section {
        case .documents:
            String(localized: "collection.connectToBrowseThis", defaultValue: "Connect to browse this collection.")
        case .aggregation:
            String(
                localized: "collection.connectToRunPipelines",
                defaultValue: "Connect to run pipelines on this collection.")
        case .indexes:
            String(localized: "collection.connectToSeeThis", defaultValue: "Connect to see this collection's indexes.")
        }
    }
}
