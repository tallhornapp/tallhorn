import AppKit
import BisonAXID
import BisonDomain
import BisonFeatures
import SuiteCore
import SuiteDesign
import SuiteUI
import SwiftUI
import UniformTypeIdentifiers

/// "Connect a Client…" (MCP-14): how to add Bison to an AI client, with Copy, Open and Add to File actions.
struct ClientSetupSheet: View {
    @Bindable var model: ClientSetupModel
    @Environment(\.dismiss) private var dismiss

    /// Inside the Settings window it opens from (Settings ▸ Agents), never sticking out past its edges.
    static let size = CGSize(width: SettingsLayout.sheetWidth, height: 520)

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            Text(String(localized: "clientSetupSheet.connectAClient", defaultValue: "Connect a Client")).font(
                .title2.weight(.semibold))
            if let problem = model.problem {
                ContentUnavailableView {
                    Label(problem.title, systemImage: "sparkles.slash")
                } description: {
                    Text(problem.message)
                }
            } else {
                Picker(String(localized: "clientSetupSheet.client", defaultValue: "Client"), selection: $model.client) {
                    ForEach(model.clients, id: \.self) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier(AXID.Agents.clientPicker)
                if let guide = model.displayedGuide {
                    ScrollView {
                        VStack(alignment: .leading, spacing: Spacing.l) {
                            ForEach(Array(guide.artifacts.enumerated()), id: \.offset) { index, artifact in
                                artifactView(artifact, index: index)
                            }
                            if let note = guide.note {
                                Label(note, systemImage: "info.circle").foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                Toggle(
                    String(localized: "clientSetupSheet.showToken", defaultValue: "Show token"),
                    isOn: $model.revealsToken)
                fileStatus
            }
            HStack {
                Spacer()
                Button(String(localized: "common.done", defaultValue: "Done")) { dismiss() }.keyboardShortcut(
                    .defaultAction)
            }
        }
        .padding(Spacing.xl)
        .frame(width: Self.size.width, height: Self.size.height)
        .accessibilityContainer(
            AXID.Agents.clientSetup,
            label: String(localized: "clientSetupSheet.connectAClient", defaultValue: "Connect a Client"))
    }

    private func artifactView(_ artifact: MCPSetupArtifact, index: Int) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text(artifact.instructions).fixedSize(horizontal: false, vertical: true)
            Text(artifact.text)
                .font(Typography.data())
                .textSelection(.enabled)
                .lineLimit(artifact.kind == .fileSnippet ? nil : 3)
                .truncationMode(.middle)
                .padding(Spacing.s)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 6))
            HStack {
                Button(String(localized: "common.copy", defaultValue: "Copy")) { copy(index) }
                if artifact.kind == .deeplink, let url = model.copyText(at: index).flatMap(URL.init(string:)) {
                    Button(
                        String(
                            localized: "clientSetupSheet.openIn", defaultValue: "Open in \(model.client.displayName)")
                    ) { NSWorkspace.shared.open(url) }
                }
                if artifact.kind == .fileSnippet, model.canUpdateConfigFile {
                    Button(String(localized: "clientSetupSheet.addToFile", defaultValue: "Add to File…")) {
                        addToFile(suggested: artifact.targetPath)
                    }
                    .help(
                        String(
                            localized: "clientSetupSheet.addsOrUpdatesBisons",
                            defaultValue: "Adds or updates Tallhorn's entry and keeps everything else in the file")
                    )
                    .accessibilityIdentifier(AXID.Agents.addToFile)
                    // An open panel can only pick a file that exists; a client set up for the first time has none.
                    Button(String(localized: "clientSetupSheet.createFile", defaultValue: "Create File…")) {
                        createFile(suggested: artifact.targetPath)
                    }
                    .help(
                        String(
                            localized: "clientSetupSheet.createsTheFile",
                            defaultValue:
                                "Creates the configuration file with Tallhorn's entry, for a client that has none yet"
                        )
                    )
                    .accessibilityIdentifier(AXID.Agents.createFile)
                }
                if let path = artifact.targetPath {
                    Text(path).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder private var fileStatus: some View {
        switch model.fileResult {
        case .success(let previous)?:
            Label(
                previous == .configured
                    ? String(
                        localized: "clientSetupSheet.theFileAlreadyHad",
                        defaultValue: "The file already had this setup.")
                    : String(
                        localized: "clientSetupSheet.savedRestartTheClient",
                        defaultValue: "Saved. Restart the client to pick up the change."),
                systemImage: "checkmark.circle.fill"
            )
            .foregroundStyle(.green)
        case .failure(let problem)?:
            Label("\(problem.title) \(problem.message)", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        case nil:
            EmptyView()
        }
    }

    /// Snippets carry the token: copied as concealed so clipboard history doesn't keep it.
    private func copy(_ index: Int) {
        guard let text = model.copyText(at: index) else { return }
        SecretPasteboard.copy(text)
    }

    /// The sandbox only lets Bison touch a file the user picks, so the client's config file is chosen here.
    private func addToFile(suggested path: String?) {
        let panel = Self.configurationPanel(suggested: path)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            model.addToFile(at: url)
        }
    }

    /// A save panel for a config file that doesn't exist yet. Saving over one that does merges Bison's entry into
    /// it all the same: nothing else in the file is lost.
    private func createFile(suggested path: String?) {
        let panel = Self.newConfigurationPanel(suggested: path)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            model.addToFile(at: url)
        }
    }

    /// An open panel for the client's configuration file, starting at the path the client documents.
    static func configurationPanel(suggested path: String?) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.message = String(
            localized: "clientSetupSheet.chooseTheClientsConfiguration",
            defaultValue: "Choose the client's configuration file.")
        panel.prompt = String(localized: "clientSetupSheet.addBison", defaultValue: "Add Tallhorn")
        place(panel, at: path)
        return panel
    }

    /// A save panel for creating the client's configuration file where the client looks for it.
    static func newConfigurationPanel(suggested path: String?) -> NSSavePanel {
        let panel = NSSavePanel()
        panel.showsHiddenFiles = true
        panel.canCreateDirectories = true
        // Every client set up through a file reads JSON from a name it expects: keep the extension, and show it.
        panel.allowedContentTypes = [.json]
        panel.isExtensionHidden = false
        panel.message = String(
            localized: "clientSetupSheet.createTheClientsConfiguration",
            defaultValue: "Create the client's configuration file.")
        panel.prompt = String(localized: "clientSetupSheet.create", defaultValue: "Create")
        place(panel, at: path)
        return panel
    }

    private static func place(_ panel: NSSavePanel, at path: String?) {
        guard let path else { return }
        let expanded = expandingHome(in: path)
        let url = URL(fileURLWithPath: expanded)
        // A path still relative here (`~user`, or no home folder) would resolve against the working directory.
        if expanded.hasPrefix("/") { panel.directoryURL = url.deletingLastPathComponent() }
        panel.nameFieldStringValue = url.lastPathComponent
    }

    /// `path` with a leading `~` replaced by the user's real home folder. In the sandbox, `expandingTildeInPath`
    /// gives the app's container, where no client keeps its config.
    static func expandingHome(in path: String, home: String? = UserHomeDirectory.path) -> String {
        guard let home, path == "~" || path.hasPrefix("~/") else { return path }
        return home + path.dropFirst()
    }
}
