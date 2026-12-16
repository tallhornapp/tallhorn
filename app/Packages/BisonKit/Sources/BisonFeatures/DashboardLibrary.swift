import BisonDomain
import Darwin
import Foundation
import OSLog

/// Dashboards as `.dashboard.json` files in one folder (DSH-01), so a team can keep them in a git repository.
///
/// File work runs off the main actor (`@concurrent`): listing reads and decodes every file in the folder.
nonisolated public final class FolderDashboardStore: DashboardStore {
    public let folder: URL
    private let usesTrash: Bool

    /// `usesTrash: false` deletes outright (tests: nothing lands in the user's Trash).
    public init(folder: URL, usesTrash: Bool = true) {
        self.folder = folder
        self.usesTrash = usesTrash
    }

    @concurrent public func list() async throws -> [DashboardSummary] {
        // A folder that doesn't exist yet simply has no dashboards; it's created on the first save.
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        let suffix = "." + DashboardFile.fileExtension
        return names.filter { $0.hasSuffix(suffix) && !$0.hasPrefix(".") }.map { name in
            let id = String(name.dropLast(suffix.count))
            do {
                return DashboardSummary(id: id, title: try decode(id).dashboard.title)
            } catch let error as DashboardFileError {
                return DashboardSummary(id: id, title: id, problem: error.message)
            } catch {
                return DashboardSummary(
                    id: id, title: id,
                    problem: String(
                        localized: "dashboardLibrary.bisonCouldntReadThis",
                        defaultValue: "Tallhorn couldn't read this file."))
            }
        }.sortedByTitle()
    }

    @concurrent public func read(_ id: String) async throws -> (dashboard: Dashboard, revision: DashboardRevision) {
        try decode(id)
    }

    @concurrent public func save(_ dashboard: Dashboard, id: String, replacing expected: DashboardRevision?)
        async throws -> DashboardRevision
    {
        let url = try url(for: id)
        let data = DashboardFile.encode(dashboard)
        let current = try Self.contents(of: url)
        if let expected, current != expected.bytes { throw DashboardFileChanged() }
        // An unchanged dashboard leaves the file (and its git status) alone.
        guard current != data else { return DashboardRevision(data) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return DashboardRevision(data)
    }

    @concurrent public func create(_ dashboard: Dashboard) async throws -> String {
        var taken = Set(try await list().map(\.id))
        let data = DashboardFile.encode(dashboard)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var id = DashboardNaming.uniqueID(for: dashboard.title, existing: taken)
        while try !Self.createExclusively(data, at: try url(for: id)) {
            // The file system takes the name for an existing file's ("Opſ" for "Ops", "Strasse" for "Straße").
            taken.insert(id)
            id = DashboardNaming.uniqueID(for: dashboard.title, existing: taken)
        }
        return id
    }

    /// Writes `data` as a new file at `url`, all at once; false, writing nothing there, when the file system already
    /// has a file by that name by its own rules (case folding, Unicode normalization). Creating a dashboard must never
    /// write over another one: no one approved that, and the file may be shared.
    static func createExclusively(_ data: Data, at url: URL) throws -> Bool {
        let staged = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        try data.write(to: staged)
        // Gone after a rename; left (and removed here) when the name was taken.
        defer { try? FileManager.default.removeItem(at: staged) }
        let failure = staged.withUnsafeFileSystemRepresentation { from in
            url.withUnsafeFileSystemRepresentation { to -> Int32 in
                guard let from, let to else { return ENOENT }
                return renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
            }
        }
        if failure == EEXIST { return false }
        guard failure == 0 else { throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO) }
        return true
    }

    @concurrent public func delete(_ id: String) async throws {
        let url = try url(for: id)
        guard usesTrash else { return try FileManager.default.removeItem(at: url) }
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        } catch let error as CocoaError where error.code == .featureUnsupported {
            try FileManager.default.removeItem(at: url)
        }
    }

    private func decode(_ id: String) throws -> (dashboard: Dashboard, revision: DashboardRevision) {
        guard let data = try Self.contents(of: try url(for: id)) else { throw CocoaError(.fileReadNoSuchFile) }
        guard data.count <= DashboardFile.maxBytes else {
            throw DashboardFileError(
                .invalid,
                String(
                    localized: "dashboardLibrary.theFileIsToo", defaultValue: "The file is too large to be a dashboard."
                ))
        }
        return (try DashboardFile.decode(data), DashboardRevision(data))
    }

    /// The file's bytes, or nil when there's no file. Files are shared, so this reads only a regular file (following
    /// a symlink to what it names) and at most one byte past the size limit: a link to a device, a pipe or a huge
    /// file can't stall Bison or fill its memory. The descriptor is opened non-blocking and checked, so nothing can
    /// be swapped in between a check and the read.
    static func contents(of url: URL) throws -> Data? {
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
            throw DashboardFileError(
                .notADashboard,
                String(localized: "dashboardFile.thisIsntABison", defaultValue: "This isn't a Tallhorn dashboard file.")
            )
        }
        var data = Data()
        while data.count <= DashboardFile.maxBytes,
            let chunk = try handle.read(upToCount: DashboardFile.maxBytes + 1 - data.count), !chunk.isEmpty
        {
            data.append(chunk)
        }
        return data
    }

    /// Ids are file names, never paths: nothing outside the folder can be named.
    private func url(for id: String) throws -> URL {
        guard !id.isEmpty, !id.contains("/"), !id.contains(":"), !id.hasPrefix(".") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return folder.appendingPathComponent("\(id).\(DashboardFile.fileExtension)")
    }
}

/// Where this Mac keeps dashboards, and what their connection aliases mean here (DSH-01, DSH-02).
///
/// The folder defaults to `Dashboards` in the data directory; the user can choose any folder (a git checkout), which
/// is remembered with a security-scoped bookmark. Both the bookmark and the alias bindings stay in a local
/// `Dashboards.json` next to the database: they describe this Mac, so they never go into a shared dashboard. That file
/// is read and written off the main actor (resolving a bookmark can wait on a slow volume); `ready()` waits for it to
/// be read.
@Observable
public final class DashboardLibrary {
    public private(set) var store: any DashboardStore
    /// The folder in use; nil when dashboards are only in memory (the demo catalog).
    public private(set) var folder: URL?
    public private(set) var bindings: DashboardBindings
    public var isDefaultFolder: Bool { folder == defaultFolder }

    private let usesTrash: Bool
    /// The store for a folder (tests wrap it, to change files mid-call).
    private let makeStore: (_ folder: URL, _ usesTrash: Bool) -> any DashboardStore
    private let settingsFile: SettingsFile?
    private let defaultFolder: URL?
    /// What the settings file says about the folder, kept for the next write.
    @ObservationIgnored private var saved = Settings()
    /// Held for the app's lifetime (the library lives as long as the app), released when the folder changes.
    @ObservationIgnored private var scopedFolder: URL?
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var writes = 0

    /// Files on disk: settings in `settingsURL`, dashboards in the chosen folder or `defaultFolder`.
    public convenience init(settingsURL: URL, defaultFolder: URL, usesTrash: Bool = true) {
        self.init(settingsURL: settingsURL, defaultFolder: defaultFolder, usesTrash: usesTrash) {
            FolderDashboardStore(folder: $0, usesTrash: $1)
        }
    }

    /// Like `init(settingsURL:defaultFolder:usesTrash:)`, with each folder's store made by `makeStore`.
    init(
        settingsURL: URL, defaultFolder: URL, usesTrash: Bool,
        makeStore: @escaping (_ folder: URL, _ usesTrash: Bool) -> any DashboardStore
    ) {
        self.usesTrash = usesTrash
        self.makeStore = makeStore
        self.defaultFolder = defaultFolder
        settingsFile = SettingsFile(url: settingsURL)
        bindings = DashboardBindings()
        folder = defaultFolder
        store = makeStore(defaultFolder, usesTrash)
        loading = Task { await self.loadSettings() }
    }

    /// Only in memory: nothing is written.
    public init(store: any DashboardStore, bindings: DashboardBindings = DashboardBindings()) {
        self.store = store
        self.bindings = bindings
        makeStore = { FolderDashboardStore(folder: $0, usesTrash: $1) }
        settingsFile = nil
        defaultFolder = nil
        folder = nil
        usesTrash = true
    }

    /// Waits until the settings file has been read, so `folder`, `store` and `bindings` are this Mac's.
    public func ready() async { await loading?.value }

    /// Uses `url` (chosen by the user in an open panel) from now on, and remembers it.
    public func useFolder(_ url: URL) async throws {
        guard let settingsFile else { return }
        await ready()
        scopedFolder?.stopAccessingSecurityScopedResource()
        // An open panel's URL grants access only while accessed, and a bookmark can be made only then.
        scopedFolder = url.startAccessingSecurityScopedResource() ? url : nil
        folder = url
        store = makeStore(url, usesTrash)
        saved = Settings(folderBookmark: await settingsFile.bookmark(for: url), folderPath: url.path)
        try await saveSettings()
    }

    /// Back to the `Dashboards` folder in the data directory.
    public func useDefaultFolder() async throws {
        guard let defaultFolder else { return }
        await ready()
        scopedFolder?.stopAccessingSecurityScopedResource()
        scopedFolder = nil
        folder = defaultFolder
        store = makeStore(defaultFolder, usesTrash)
        saved = Settings()
        try await saveSettings()
    }

    /// Remembers which connection `alias` means on this Mac (nil forgets it).
    public func bind(_ alias: String, to connection: UUID?) async throws {
        await ready()
        bindings.connections[alias] = connection
        try await saveSettings()
    }

    // MARK: Settings file

    nonisolated fileprivate struct Settings: Codable, Sendable {
        var folderBookmark: Data?
        var folderPath: String?
        var bindings: [String: String] = [:]
    }

    private func loadSettings() async {
        guard let settingsFile else { return }
        let loaded = await settingsFile.read()
        saved = loaded.settings
        bindings = DashboardBindings(loaded.settings.bindings.compactMapValues(UUID.init(uuidString:)))
        if let chosen = loaded.folder {
            folder = chosen
            scopedFolder = loaded.isAccessing ? chosen : nil
            store = makeStore(chosen, usesTrash)
        }
    }

    /// Writes what's in memory now; writes land in order, so the file ends with the latest.
    private func saveSettings() async throws {
        guard let settingsFile else { return }
        writes += 1
        var settings = saved
        settings.bindings = bindings.connections.mapValues(\.uuidString)
        try await settingsFile.write(settings, number: writes)
    }
}

/// `Dashboards.json`, read and written off the main actor.
private actor SettingsFile {
    nonisolated struct Loaded: Sendable {
        var settings = DashboardLibrary.Settings()
        /// The chosen folder: from its bookmark when there is one (the sandbox needs it), else the path.
        var folder: URL?
        var isAccessing = false
    }

    nonisolated private static let logger = Logger(subsystem: "app.tallhorn.features", category: "dashboards")
    let url: URL
    /// The newest write so far: an older one arriving later is skipped.
    private var written = 0

    init(url: URL) { self.url = url }

    func read() -> Loaded {
        guard let data = try? Data(contentsOf: url) else { return Loaded() }
        let settings: DashboardLibrary.Settings
        do {
            settings = try JSONDecoder().decode(DashboardLibrary.Settings.self, from: data)
        } catch {
            Self.logger.error(
                "Ignoring unreadable dashboard settings: \(String(describing: error), privacy: .private)")
            return Loaded()
        }
        var loaded = Loaded(settings: settings)
        if let bookmark = settings.folderBookmark {
            var stale = false
            loaded.folder = try? URL(
                resolvingBookmarkData: bookmark, options: .withSecurityScope, relativeTo: nil,
                bookmarkDataIsStale: &stale)
        }
        if loaded.folder == nil {
            loaded.folder = settings.folderPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
        }
        loaded.isAccessing = loaded.folder?.startAccessingSecurityScopedResource() ?? false
        return loaded
    }

    func bookmark(for folder: URL) -> Data? {
        try? folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    func write(_ settings: DashboardLibrary.Settings, number: Int) throws {
        guard number > written else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(settings).write(to: url, options: .atomic)
        written = number
    }
}

extension DashboardLibrary {
    /// The demo catalog's dashboard: every widget kind, on the "Sample" connection's shop data. The in-memory engine
    /// has no `$group`, so charts count rows per value instead of grouping on the server.
    public static var demoDashboards: [String: Dashboard] {
        func source(_ collection: String, _ query: String, limit: Int = DataSource.maxLimit) -> DataSource {
            DataSource(connection: "Sample", database: "qa_shop", collection: collection, query: query, limit: limit)
        }
        let shop = Dashboard(
            title: String(localized: "dashboardLibrary.shopOverview", defaultValue: "Shop Overview"),
            widgets: [
                DashboardWidget(
                    id: "paid", title: String(localized: "dashboardLibrary.paidOrders", defaultValue: "Paid orders"),
                    kind: .metric(
                        MetricSpec(unit: String(localized: "dashboardLibrary.orders", defaultValue: "orders"))),
                    source: source("orders", "db.orders.countDocuments({ status: 'paid' })"), width: 1, height: .small),
                DashboardWidget(
                    id: "users", title: String(localized: "dashboardLibrary.users", defaultValue: "Users"),
                    kind: .metric(MetricSpec()),
                    source: source("users", "db.users.countDocuments({})"), width: 1, height: .small),
                DashboardWidget(
                    id: "notes", title: String(localized: "dashboardLibrary.about", defaultValue: "About"),
                    kind: .text(
                        String(
                            localized:
                                "dashboardLibrary.dashboardsAreFilesYou",
                            defaultValue:
                                "Dashboards are files you can keep in **git**. Each widget runs one read-only query.")),
                    source: nil, width: 2, height: .small),
                DashboardWidget(
                    id: "status",
                    title: String(localized: "dashboardLibrary.ordersByStatus", defaultValue: "Orders by status"),
                    kind: .chart(ChartSpec(mark: .bar, x: "status")),
                    source: source("orders", "db.orders.find({}, { status: 1 })")),
                DashboardWidget(
                    id: "plans",
                    title: String(localized: "dashboardLibrary.usersByPlan", defaultValue: "Users by plan"),
                    kind: .chart(ChartSpec(mark: .pie, x: "plan")),
                    source: source("users", "db.users.find({}, { plan: 1 })")),
                DashboardWidget(
                    id: "latest",
                    title: String(localized: "dashboardLibrary.latestOrders", defaultValue: "Latest orders"),
                    kind: .table(TableSpec(columns: ["userEmail", "status", "total", "createdAt"])),
                    source: source("orders", "db.orders.find().sort({ createdAt: -1 })", limit: 20), width: 4,
                    height: .large),
            ])
        return ["Shop Overview": shop]
    }
}
