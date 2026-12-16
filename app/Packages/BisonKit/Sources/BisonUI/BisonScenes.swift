import BisonAXID
import BisonFeatures
import SwiftUI

/// All of Bison's scenes, so the app target's `@main` stays a one-liner.
public struct BisonScenes: Scene {
    private let environment: AppEnvironment

    public init(environment: AppEnvironment) {
        self.environment = environment
        let workspace = environment.workspace
        let dashboards = environment.dashboards
        let agents = environment.agents
        AppQuit.hasUnsavedWork = { workspace.hasUnsavedEditorWork || dashboards.current?.builder != nil }
        AppQuit.discardEditors = {
            workspace.discardEditorsForQuit()
            dashboards.current?.builder = nil
            agents.cancelEnable()
        }
    }

    public var body: some Scene {
        Window(String(localized: "bisonScenes.bison", defaultValue: "Tallhorn"), id: SceneID.main) {
            // Agent access starts with the app (`AppEnvironment.withAgentUI`), not with this window.
            MainWindow(
                model: environment.workspace, agents: environment.agents, queryBuilder: environment.queryBuilder,
                dashboards: environment.dashboards, updates: environment.updates
            )
            .animationsEnabled(environment.configuration.animationsEnabled)
            // @AppStorage follows the launch's preferences: isolated ones in test/QA runs, never the person's.
            .defaultAppStorage(environment.configuration.defaults)
        }
        .defaultSize(MainWindowLayout.defaultSize)
        .commands {
            SidebarCommands()
            BisonCommands(
                workspace: environment.workspace, dashboards: environment.dashboards, updates: environment.updates)
        }

        Window(String(localized: "bisonScenes.agentActivity", defaultValue: "Agent Activity"), id: SceneID.audit) {
            if let auditLog = environment.agents.auditLog {
                AuditLogWindow(model: auditLog)
            } else {
                ContentUnavailableView(
                    String(localized: "bisonScenes.noActivityLog", defaultValue: "No Activity Log"),
                    systemImage: "list.bullet.rectangle",
                    description: Text(
                        String(
                            localized: "bisonScenes.bisonCouldntOpenIts",
                            defaultValue: "Tallhorn couldn't open its database.")))
            }
        }
        .defaultSize(AuditLogWindow.defaultSize)

        Window(
            String(localized: "bisonScenes.acknowledgements", defaultValue: "Acknowledgements"),
            id: SceneID.acknowledgements
        ) {
            AcknowledgementsView()
        }
        .defaultSize(AcknowledgementsView.defaultSize)

        Settings {
            SettingsRoot(agents: environment.agents, updates: environment.updates)
                .animationsEnabled(environment.configuration.animationsEnabled)
                .defaultAppStorage(environment.configuration.defaults)
        }
    }
}

public enum SceneID {
    public static let main = "main"
    public static let audit = "audit"
    public static let acknowledgements = "acknowledgements"
}

/// Menu bar commands. Text-only (no icons), every command has a shortcut where it's frequent.
struct BisonCommands: Commands {
    let workspace: WorkspaceModel
    var dashboards: DashboardsModel?
    var updates: UpdatesModel?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openURL) private var openURL

    var body: some Commands {
        // Replaces the stock item, which only says "Help isn't available" without a help book. The privacy policy
        // must be reachable inside the app (App Review guideline 5.1.1(i)).
        CommandGroup(replacing: .help) {
            HelpCommands(open: { openURL($0) }, showAcknowledgements: { openWindow(id: SceneID.acknowledgements) })
        }
        CommandGroup(replacing: .appInfo) {
            AppInfoCommands(updates: updates) { openWindow(id: SceneID.main) }
        }
        // AppKit's own Quit does nothing while a sheet is up (QA F-M7-5).
        CommandGroup(replacing: .appTermination) {
            Button(String(localized: "bisonScenes.quitBison", defaultValue: "Quit Tallhorn")) {
                AppQuit.quit(askFirst: AppQuit.hasUnsavedWork())
            }
            .keyboardShortcut("q")
        }
        CommandGroup(replacing: .newItem) {
            Button(String(localized: "bisonScenes.newConnection", defaultValue: "New Connection…")) {
                openWindow(id: SceneID.main)
                workspace.beginNewConnection()
            }
            .keyboardShortcut("n")
        }
        CommandMenu(String(localized: "common.connection", defaultValue: "Connection")) {
            Button(String(localized: "common.connect", defaultValue: "Connect")) {
                Task { await workspace.connectSelection() }
            }
            .keyboardShortcut("k", modifiers: [.command, .shift])
            .disabled(!workspace.canConnectSelection)
            Button(
                workspace.isSelectionConnecting
                    ? String(localized: "bisonScenes.cancelConnecting", defaultValue: "Cancel Connecting")
                    : String(localized: "bisonScenes.disconnect", defaultValue: "Disconnect")
            ) {
                Task { await workspace.disconnectSelection() }
            }
            .keyboardShortcut("k", modifiers: [.command, .option])
            .disabled(!workspace.isSelectionConnected && !workspace.isSelectionConnecting)
            Button(String(localized: "common.refresh", defaultValue: "Refresh")) {
                Task { await workspace.refreshSelection() }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(!workspace.isSelectionConnected)
            Divider()
            // These show a sheet or the result on the main window, so they bring it back if it was closed.
            Button(String(localized: "bisonScenes.editConnection", defaultValue: "Edit Connection…")) {
                openWindow(id: SceneID.main)
                workspace.editSelection()
            }
            .keyboardShortcut("i")
            .disabled(workspace.selectedConnection == nil)
            Button(String(localized: "bisonScenes.duplicateConnection", defaultValue: "Duplicate Connection")) {
                openWindow(id: SceneID.main)
                workspace.duplicateSelection()
            }
            .keyboardShortcut("d")
            .disabled(workspace.selectedConnection == nil)
            Divider()
            // No ⌘⌫: it would steal "delete to line start" in text fields.
            Button(String(localized: "bisonScenes.deleteConnection", defaultValue: "Delete Connection…")) {
                openWindow(id: SceneID.main)
                workspace.deleteSelection()
            }
            .disabled(workspace.selectedConnection == nil)
        }
        CommandMenu(String(localized: "queryCommands.query", defaultValue: "Query")) {
            QueryCommands(workspace: workspace)
        }
        if let dashboards {
            CommandMenu(String(localized: "bisonScenes.dashboard", defaultValue: "Dashboard")) {
                DashboardCommands(dashboards: dashboards) { openWindow(id: SceneID.main) }
            }
        }
    }
}

/// The Dashboard menu (DSH-06): the same actions as the dashboard's bar, with shortcuts.
struct DashboardCommands: View {
    let dashboards: DashboardsModel
    let showMainWindow: () -> Void

    var body: some View {
        let current = dashboards.current
        Button(String(localized: "common.newDashboard", defaultValue: "New Dashboard")) {
            showMainWindow()
            Task { await dashboards.create() }
        }
        .keyboardShortcut("n", modifiers: [.command, .option])
        Divider()
        Button(String(localized: "common.refresh", defaultValue: "Refresh")) { current?.run() }
            .keyboardShortcut("r")
            .disabled(current == nil)
        Button(
            current?.isEditing == true
                ? String(localized: "bisonScenes.doneEditing", defaultValue: "Done Editing")
                : String(localized: "bisonScenes.editDashboard", defaultValue: "Edit Dashboard")
        ) {
            showMainWindow()
            dashboards.toggleEditing()
        }
        .keyboardShortcut("e", modifiers: [.command, .option])
        .disabled(current == nil)
        Button(String(localized: "bisonScenes.addWidget", defaultValue: "Add Widget…")) {
            showMainWindow()
            current?.beginAddingWidget()
        }
        .keyboardShortcut("a", modifiers: [.command, .option])
        .disabled(current == nil)
        Divider()
        DashboardFolderCommands(dashboards: dashboards, showMainWindow: showMainWindow)
    }
}

/// The top of the app menu: About Tallhorn and, only in a copy that can check for a newer version, Check for Updates…
/// (UPD-01, UPD-03).
struct AppInfoCommands: View {
    let updates: UpdatesModel?
    let showMainWindow: () -> Void

    var body: some View {
        // The standard About panel, with the privacy policy and terms of use under the version.
        Button(String(localized: "bisonScenes.aboutBison", defaultValue: "About Tallhorn")) { AboutPanel.show() }
        if let updates {
            Button(String(localized: "updates.checkForUpdates", defaultValue: "Check for Updates…")) {
                // The answer shows in the main window, so bring it back if it was closed.
                showMainWindow()
                Task { await updates.checkNow() }
            }
            .disabled(updates.isChecking)
            .accessibilityIdentifier(AXID.Updates.checkForUpdates)
        }
    }
}

/// The Help menu: Bison Help, the privacy policy and the terms of use open on Bison's website; Acknowledgements is a
/// window.
struct HelpCommands: View {
    let open: (URL) -> Void
    let showAcknowledgements: () -> Void

    var body: some View {
        if let support = BisonLinks.support {
            Button(String(localized: "bisonScenes.bisonHelp", defaultValue: "Tallhorn Help")) { open(support) }
                .keyboardShortcut("?")
        }
        if let privacy = BisonLinks.privacyPolicy {
            Button(LegalLinks.privacyPolicyTitle) { open(privacy) }
        }
        if let terms = BisonLinks.termsOfUse {
            Button(LegalLinks.termsOfUseTitle) { open(terms) }
        }
        Divider()
        Button(String(localized: "bisonScenes.acknowledgements", defaultValue: "Acknowledgements")) {
            showAcknowledgements()
        }
    }
}

extension View {
    /// Turns animations off for UI tests (deterministic timing).
    func animationsEnabled(_ enabled: Bool) -> some View {
        transaction { if !enabled { $0.disablesAnimations = true } }
    }
}
