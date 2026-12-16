import BisonDomain
import Foundation
import Observation
import SuiteCore

/// The Dashboards section of the sidebar (DSH-01, DSH-06): the dashboards in the folder, the folder itself, and the
/// dashboard that's open.
@Observable
public final class DashboardsModel {
    public private(set) var summaries: [DashboardSummary] = []
    /// The open dashboard, following the sidebar selection.
    public private(set) var current: DashboardModel?
    /// A problem opening the selected dashboard (the detail pane shows it).
    public private(set) var openProblem: Problem?
    public private(set) var problem: Problem?
    /// The folder chooser is open (from the + menu, the Dashboard menu or the sidebar).
    public var isChoosingFolder = false
    /// The window's undo manager (DSH-06): every dashboard opened here registers its edits with it, whether or not
    /// it's on screen, so an agent's edits can be undone too (DSH-07).
    public var undoManager: UndoManager? {
        didSet { if let current, current.undoManager == nil { current.undoManager = undoManager } }
    }

    public let library: DashboardLibrary
    private let workspace: WorkspaceModel
    private let clock: any Clock<Duration>
    private let now: @Sendable () -> Date
    /// A widget being edited when its dashboard closed under it (an agent changed the selection): the builder opens
    /// on it again when that dashboard does.
    private var parked: (dashboardID: String, draft: WidgetDraft)?

    public init(
        workspace: WorkspaceModel, library: DashboardLibrary, clock: any Clock<Duration> = ContinuousClock(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.workspace = workspace
        self.library = library
        self.clock = clock
        self.now = now
    }

    /// The dashboards as the sidebar lists them: the open one under the title it has now, renamed or not saved yet
    /// (QA F-M12-2: the row kept its old title until Reload Dashboards).
    public var listedSummaries: [DashboardSummary] {
        guard let current else { return summaries }
        return summaries.map { summary in
            guard summary.id == current.id, summary.problem == nil else { return summary }
            var renamed = summary
            renamed.title = current.dashboard.title
            return renamed
        }
    }

    /// The title of dashboard `id`, as the window shows it.
    public func title(of id: String) -> String? {
        listedSummaries.first { $0.id == id }?.title ?? (current?.id == id ? current?.dashboard.title : nil)
    }

    /// The folder's path for display, or nil when dashboards are only in memory.
    public var folderPath: String? { library.folder.map { ($0.path as NSString).abbreviatingWithTildeInPath } }

    public var selectedID: String? {
        if case .dashboard(let id)? = workspace.selection { return id }
        return nil
    }

    // MARK: List

    /// Re-reads the folder and the open dashboard (the files may have changed: a `git pull`, another editor), or tries
    /// again to open the selected one when it couldn't be opened.
    public func reload() async {
        await refreshList()
        if let current {
            do {
                try await current.reloadFromDisk()
            } catch {
                // Gone or unreadable now: it closes, saying why, as opening it would.
                guard self.current === current else { return }
                closeCurrent()
                openProblem = Self.openProblem(error)
            }
        } else if openProblem != nil {
            await openSelection()
        }
    }

    /// Re-reads the folder's list of dashboards, and nothing else: no dashboard is reloaded, opened or run.
    public func refreshList() async {
        await library.ready()
        do {
            summaries = try await library.store.list()
        } catch {
            summaries = []
            problem = Problem(
                title: String(
                    localized: "dashboards.couldntReadTheDashboards",
                    defaultValue: "Couldn't read the dashboards folder"), message: error.localizedDescription)
        }
    }

    // MARK: Agents (DSH-07)

    /// Why an agent's call didn't open a dashboard. Nothing was opened or run, and the user's view is as it was.
    enum AgentOpenRefusal: Error, Equatable {
        /// What Bison would show isn't the version the call was checked against: its file changed, or the connections
        /// its widgets run on did.
        case changed
        /// Something else was opened meanwhile (by the user or another call), or the dashboards folder changed.
        case userMovedOn
        /// The file can't be read now.
        case unreadable(Problem)
    }

    /// The dashboards as an agent's call reads them before its policy check: every readable file in the folder, and
    /// for the open dashboard what it shows (its file's version if that changed outside Bison since). It only reads:
    /// unlike Reload it opens, reloads and runs nothing, so nothing runs that the policy hasn't checked, and the
    /// sidebar's list (and any problem it shows) stays as it is.
    func dashboardsForAgent() async -> [(id: String, dashboard: Dashboard)] {
        await library.ready()
        guard let summaries = try? await library.store.list() else { return [] }
        var dashboards: [(id: String, dashboard: Dashboard)] = []
        for summary in summaries where summary.problem == nil {
            let dashboard =
                if let model = current, model.id == summary.id {
                    try? await model.versionForAgent()
                } else {
                    try? await library.store.load(summary.id)
                }
            if let dashboard { dashboards.append((summary.id, dashboard)) }
        }
        return dashboards
    }

    /// Opens dashboard `id` for an agent's call (DSH-07), and runs it, only when `isChecked` approves the version
    /// Bison would show: the one the call was checked against. The check and the run have nothing suspended between
    /// them, and the model is open before the selection moves to it, so the sidebar's own open finds it open and never
    /// reads the file again. An open dashboard is brought up to its file only when that's the checked version. The
    /// user's own opens (`openSelection`) are unchanged.
    func openForAgent(_ id: String, isChecked: (Dashboard) -> Bool) async throws(AgentOpenRefusal) -> DashboardModel {
        await library.ready()
        let selection = workspace.selection
        if let model = current, model.id == id {
            // Checked as the reload would show it, together with the user still being where they were: a model the
            // user closed meanwhile mustn't run.
            var movedOn = false
            let shown: Bool
            do {
                shown = try await model.reloadForAgent { dashboard in
                    movedOn = current !== model || workspace.selection != selection
                    return !movedOn && isChecked(dashboard)
                }
            } catch {
                throw .unreadable(Self.openProblem(error))
            }
            if movedOn { throw .userMovedOn }
            guard shown else { throw .changed }
            workspace.selection = .dashboard(id)
            return model
        }
        let folder = library.folder
        let file: (dashboard: Dashboard, revision: DashboardRevision)
        do {
            file = try await library.store.read(id)
        } catch {
            throw .unreadable(Self.openProblem(error))
        }
        // In another folder the same id is another dashboard, and the model would save to that folder's file.
        guard library.folder == folder else { throw .userMovedOn }
        // Another call opened it meanwhile: it shows what that call checked, which must be this call's version too,
        // and the user must still be on it (else the sidebar is about to close it, and its Undo with it).
        if let model = current, model.id == id {
            guard workspace.selection == .dashboard(id) else { throw .userMovedOn }
            guard isChecked(model.dashboard) else { throw .changed }
            return model
        }
        guard workspace.selection == selection else { throw .userMovedOn }
        guard isChecked(file.dashboard) else { throw .changed }
        return show(id, file.dashboard, revision: file.revision)
    }

    /// Opens `dashboard` (the version of `id` to show), selects it and runs it. The model is current before the
    /// selection moves, so the sidebar's own open (MainWindow's task on the selection) finds it open and reads nothing.
    /// A widget draft put aside stays put aside until the user opens its dashboard (`openSelection`): an agent's open
    /// mustn't bring it back (its builder samples its connection, which no policy checked), and a new dashboard has
    /// none.
    private func show(_ id: String, _ dashboard: Dashboard, revision: DashboardRevision) -> DashboardModel {
        closeCurrent()
        openProblem = nil
        let model = DashboardModel(
            id: id, dashboard: dashboard, revision: revision, workspace: workspace, library: library,
            undoManager: undoManager, clock: clock, now: now)
        current = model
        workspace.selection = .dashboard(id)
        model.run()
        return model
    }

    /// Opens the selected dashboard (or closes it when the selection moved elsewhere). Keeps an open dashboard
    /// (and its results) when it's selected again.
    public func openSelection() async {
        await library.ready()
        guard let id = selectedID else {
            closeCurrent()
            openProblem = nil
            return
        }
        guard current?.id != id else { return }
        closeCurrent()
        openProblem = nil
        do {
            let (dashboard, revision) = try await library.store.read(id)
            // The selection moved on meanwhile, or another call opened it first.
            guard selectedID == id, current == nil else { return }
            let model = DashboardModel(
                id: id, dashboard: dashboard, revision: revision, workspace: workspace, library: library,
                undoManager: undoManager, clock: clock, now: now)
            current = model
            // On behalf of whoever made the selection, whoever opens it (the window, Reload, Try Again): what an
            // agent selected never connects, or brings back a widget builder, as the user (CONN-16).
            ConnectInitiator.$current.withValue(workspace.selectionInitiator) {
                if let parked, parked.dashboardID == id {
                    self.parked = nil
                    model.resume(parked.draft)
                }
                model.run()
            }
        } catch {
            guard selectedID == id else { return }
            openProblem = Self.openProblem(error)
        }
    }

    private static func openProblem(_ error: any Error) -> Problem {
        Problem(
            title: String(localized: "dashboards.cantOpenThisDashboard", defaultValue: "Can't open this dashboard"),
            message: (error as? DashboardFileError)?.message ?? error.localizedDescription)
    }

    /// Closes the open dashboard: its run stops, its Undo actions go (Undo must never reach a dashboard that isn't
    /// open), and a widget being edited is kept for when it opens again.
    private func closeCurrent() {
        guard let model = current else { return }
        if let draft = model.closeBuilder() { parked = (model.id, draft) }
        model.cancel()
        model.discardUndo()
        current = nil
    }

    // MARK: Changes

    /// Creates an empty dashboard, opens it in edit mode and returns its id.
    @discardableResult
    public func create(title: String = String(localized: "common.newDashboard", defaultValue: "New Dashboard")) async
        -> String?
    {
        await library.ready()
        do {
            let dashboard = Dashboard(title: title)
            let id = try await library.store.create(dashboard)
            // Only the list: reloading the open dashboard would run its file's latest version just before it closes.
            await refreshList()
            // The dashboard as written (the stores write `DashboardFile.encode`), not the file read back: a file swapped
            // in meanwhile never runs (an agent's call must run nothing its policy didn't check), and the first save
            // finds it changed instead of overwriting it.
            show(id, dashboard, revision: DashboardRevision(DashboardFile.encode(dashboard))).isEditing = true
            return id
        } catch {
            problem = Problem(
                title: String(
                    localized: "dashboards.couldntCreateTheDashboard", defaultValue: "Couldn't create the dashboard"),
                message: error.localizedDescription)
            return nil
        }
    }

    public func duplicate(_ id: String) async {
        await library.ready()
        do {
            var dashboard = try await library.store.load(id)
            dashboard.title = String(localized: "dashboards.copy", defaultValue: "\(dashboard.title) Copy")
            let copy = try await library.store.create(dashboard)
            await reload()
            workspace.selection = .dashboard(copy)
            await openSelection()
        } catch {
            problem = Problem(
                title: String(
                    localized: "dashboards.couldntDuplicateTheDashboard",
                    defaultValue: "Couldn't duplicate the dashboard"), message: error.localizedDescription)
        }
    }

    /// Moves the file to the Trash, so it can be restored from there.
    public func delete(_ id: String) async {
        await library.ready()
        do {
            try await library.store.delete(id)
            if selectedID == id {
                workspace.selection = nil
                openProblem = nil
            }
            // Only this dashboard closes. Deleting one file changes no other, so no other is read, opened or run
            // (an agent's delete, approved by the user, must not run a dashboard no policy checked).
            if current?.id == id { closeCurrent() }
            // Closing it may have put its widget draft aside: nothing comes back to a deleted dashboard.
            if parked?.dashboardID == id { parked = nil }
            await refreshList()
        } catch {
            problem = Problem(
                title: String(
                    localized: "dashboards.couldntDeleteTheDashboard", defaultValue: "Couldn't delete the dashboard"),
                message: error.localizedDescription)
        }
    }

    /// Keeps dashboards in `url` from now on (DSH-01), e.g. a folder in a git repository.
    public func useFolder(_ url: URL) async {
        do {
            try await library.useFolder(url)
        } catch {
            problem = Problem(
                title: String(localized: "dashboards.couldntUseThatFolder", defaultValue: "Couldn't use that folder"),
                message: error.localizedDescription)
        }
        await folderChanged()
    }

    /// The folder picker's result: a folder to use, or why the picker failed.
    public func useFolder(from result: Result<URL, any Error>) async {
        switch result {
        case .success(let url):
            await useFolder(url)
        case .failure(let error):
            problem = Problem(
                title: String(localized: "dashboards.couldntUseThatFolder", defaultValue: "Couldn't use that folder"),
                message: error.localizedDescription)
        }
    }

    /// The file behind dashboard `id` (Show in Finder); nil for in-memory dashboards.
    public func fileURL(for id: String) -> URL? {
        library.folder?.appendingPathComponent("\(id).\(DashboardFile.fileExtension)")
    }

    /// Edit ▸ Done for the open dashboard (the Dashboard menu).
    public func toggleEditing() {
        current?.isEditing.toggle()
    }

    public func useDefaultFolder() async {
        do {
            try await library.useDefaultFolder()
        } catch {
            problem = Problem(
                title: String(localized: "dashboards.couldntUseThatFolder", defaultValue: "Couldn't use that folder"),
                message: error.localizedDescription)
        }
        await folderChanged()
    }

    public func dismissProblem() { problem = nil }

    private func folderChanged() async {
        closeCurrent()
        // The same id in another folder is another dashboard.
        parked = nil
        if selectedID != nil { workspace.selection = nil }
        await reload()
    }
}
