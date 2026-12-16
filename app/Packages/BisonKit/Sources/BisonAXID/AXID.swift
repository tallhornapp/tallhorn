/// Accessibility identifiers used by views and by XCUITest page objects (shared, never localized).
/// Keep in sync with `app/Apps/BisonUITests`; tests must find elements by these, never by label text.
/// Shared by BisonUI and the XCUITest target (which must not link UI code, so coverage stays attributable).
public enum AXID {
    public enum Main {
        public static let environmentBar = "main.environmentBar"
        public static let emptyState = "main.emptyState"
        public static let newConnectionButton = "main.newConnection"
        /// The toolbar's + menu and its items.
        public static let toolbarNew = "main.toolbar.new"
        public static let newConnectionItem = "main.new.connection"
        public static let newDashboardItem = "main.new.dashboard"
        public static let openDashboardsItem = "main.new.openDashboards"
        public static let newQueryItem = "main.new.query"
        public static let problemBanner = "main.problemBanner"
        public static let dismissProblem = "main.problemBanner.dismiss"
    }

    public enum Sidebar {
        public static let queryBuilder = "sidebar.queryBuilder"
        public static let dashboards = "sidebar.dashboards"
        public static let newDashboard = "sidebar.newDashboard"
        public static func dashboard(_ id: String) -> String { "sidebar.dashboard.\(id)" }
        public static let menuEdit = "sidebar.menu.edit"
        public static let menuDuplicate = "sidebar.menu.duplicate"
        public static func folder(_ name: String) -> String { "sidebar.folder.\(name)" }
        public static let list = "sidebar.list"
        public static func connection(_ name: String) -> String { "sidebar.connection.\(name)" }
        /// Rows below a connection name it, so two connections' `qa_shop` rows differ (QA F-M2-9).
        public static func database(_ name: String, connection: String) -> String {
            "sidebar.database.\(connection)/\(name)"
        }
        public static func collection(_ database: String, _ name: String, connection: String) -> String {
            "sidebar.collection.\(connection)/\(database).\(name)"
        }
        public static func section(_ database: String, _ collection: String, _ section: String, connection: String)
            -> String
        {
            "sidebar.section.\(connection)/\(database).\(collection).\(section)"
        }
        public static let recents = "sidebar.recents"
        public static func recent(_ database: String, _ collection: String, connection: String) -> String {
            "sidebar.recent.\(connection)/\(database).\(collection)"
        }
        public static let filter = "sidebar.filter"
        public static let clearFilter = "sidebar.clearFilter"
        public static let noResults = "sidebar.noResults"
        public static let loading = "sidebar.loading"
        public static let error = "sidebar.error"
        public static let retry = "sidebar.retry"
        public static let menuConnect = "sidebar.menu.connect"
        public static let menuRefresh = "sidebar.menu.refresh"
        public static let menuDisconnect = "sidebar.menu.disconnect"
        public static let menuCancelConnecting = "sidebar.menu.cancelConnecting"
        public static let menuDelete = "sidebar.menu.delete"
    }

    public enum Dialog {
        public static let confirmDelete = "dialog.delete.confirm"
        public static let cancelDelete = "dialog.delete.cancel"
    }

    public enum Detail {
        public static let noSelection = "detail.noSelection"
        public static let connection = "detail.connection"
        public static let database = "detail.database"
        public static let connectButton = "detail.connect"
        public static let cancelConnect = "detail.cancelConnect"
    }

    /// The database overview (UI-08).
    public enum Overview {
        public static let table = "overview.table"
        public static let filter = "overview.filter"
        public static let refresh = "overview.refresh"
        public static let summary = "overview.summary"
        public static let statsUnavailable = "overview.statsUnavailable"
        public static let databases = "overview.databases"
    }

    public enum Documents {
        public static let columnsTruncated = "documents.columnsTruncated"
        public static let elapsed = "documents.elapsed"
        public static let goToPageField = "documents.goToPage.field"
        public static let goToPage = "documents.goToPage"
        public static let view = "documents.view"
        public static let grid = "documents.grid"
        public static let empty = "documents.empty"
        public static let status = "documents.status"
        public static let previous = "documents.previous"
        public static let next = "documents.next"
        public static let cancel = "documents.cancel"
        public static let tree = "documents.tree"
        public static let json = "documents.json"
        public static let viewMode = "documents.viewMode"
        public static let insert = "documents.insert"
        public static let clearFilter = "documents.clearFilter"
        public static let writeProblem = "documents.writeProblem"
        public static let notConnected = "documents.notConnected"
    }

    public enum Query {
        public static let notRun = "query.notRun"
        public static let countProblem = "query.count.problem"
        public static let run = "query.run"
        public static let options = "query.options"
        public static let error = "query.error"
        public static let count = "query.count"
        public static let pageSize = "query.pageSize"
        public static func field(_ name: String) -> String { "query.field.\(name)" }
    }

    public enum History {
        public static let button = "history.button"
        public static let panel = "history.panel"
        public static let search = "history.search"
        public static func entry(_ filter: String) -> String { "history.entry.\(filter)" }
    }

    public enum Aggregation {
        public static let view = "aggregation.view"
        public static let mode = "aggregation.mode"
        public static let raw = "aggregation.raw"
        public static let addStage = "aggregation.addStage"
        public static let run = "aggregation.run"
        public static let output = "aggregation.output"
        public static let status = "aggregation.status"
        public static func stage(_ op: String) -> String { "aggregation.stage.\(op)" }
    }

    public enum Indexes {
        public static let view = "indexes.view"
        public static let table = "indexes.table"
        public static let create = "indexes.create"
        public static let confirmCreate = "indexes.confirmCreate"
        public static let createSheet = "indexes.createSheet"
        public static let json = "indexes.json"
        public static let mode = "indexes.mode"
        public static let keyField = "indexes.keyField"
        public static let keyKind = "indexes.keyKind"
        public static let removeKey = "indexes.removeKey"
        public static let addKey = "indexes.addKey"
        public static let name = "indexes.name"
        public static let unique = "indexes.unique"
        public static let sparse = "indexes.sparse"
        public static let hidden = "indexes.hidden"
        public static let expireAfter = "indexes.expireAfter"
        public static let partialFilter = "indexes.partialFilter"
        public static let collation = "indexes.collation"
        public static let cancelCreate = "indexes.cancelCreate"
        public static let createProblem = "indexes.createProblem"
    }

    public enum Explain {
        public static let sheet = "explain.sheet"
        public static let summary = "explain.summary"
        public static let button = "explain.button"
    }

    public enum Export {
        public static let sheet = "export.sheet"
        public static let start = "export.start"
        public static let progress = "export.progress"
        public static let done = "export.done"
        public static let button = "export.button"
        public static let scope = "export.scope"
        public static let query = "export.query"
        public static let columns = "export.columns"
    }

    public enum Acknowledgements {
        public static let list = "acknowledgements.list"
    }

    /// The Query Builder (QRY-09) and saved queries (QRY-05).
    public enum QueryBuilder {
        public static let view = "queryBuilder.view"
        public static let connection = "queryBuilder.connection"
        public static let database = "queryBuilder.database"
        public static let collection = "queryBuilder.collection"
        public static let editor = "queryBuilder.editor"
        public static let error = "queryBuilder.error"
        public static let run = "queryBuilder.run"
        public static let cancel = "queryBuilder.cancel"
        public static let save = "queryBuilder.save"
        public static let saved = "queryBuilder.saved"
        public static let newQuery = "queryBuilder.new"
        public static let results = "queryBuilder.results"
        public static let status = "queryBuilder.status"
        public static let loadMore = "queryBuilder.loadMore"
        public static let outputTab = "queryBuilder.outputTab"
        public static let console = "queryBuilder.console"
        public static let clearConsole = "queryBuilder.clearConsole"
        public static let copyConsole = "queryBuilder.copyConsole"
        public static let search = "queryBuilder.search"
        public static let saveName = "queryBuilder.saveName"
        public static let saveFolder = "queryBuilder.saveFolder"
        public static let saveScope = "queryBuilder.saveScope"
        public static let confirmSave = "queryBuilder.confirmSave"
        public static let currentQuery = "queryBuilder.currentQuery"
        public static let savedList = "queryBuilder.savedList"
        public static func savedQuery(_ name: String) -> String { "queryBuilder.savedQuery.\(name)" }
    }

    /// Dashboards (DSH-01…DSH-06).
    public enum Dashboard {
        public static let view = "dashboard.view"
        public static let problem = "dashboard.problem"
        public static let empty = "dashboard.empty"
        public static let title = "dashboard.title"
        public static let edit = "dashboard.edit"
        public static let refresh = "dashboard.refresh"
        public static let cancel = "dashboard.cancel"
        public static let refreshInterval = "dashboard.refreshInterval"
        public static let addWidget = "dashboard.addWidget"
        public static let updated = "dashboard.updated"
        public static func widget(_ id: String) -> String { "dashboard.widget.\(id)" }
        public static func widgetEdit(_ id: String) -> String { "dashboard.widget.\(id).edit" }
        public static func widgetRemove(_ id: String) -> String { "dashboard.widget.\(id).remove" }
        public static func widgetMove(_ id: String, _ direction: String) -> String {
            "dashboard.widget.\(id).move.\(direction)"
        }
        public static func bind(_ id: String) -> String { "dashboard.widget.\(id).bind" }
        public static func retry(_ id: String) -> String { "dashboard.widget.\(id).retry" }
        public static func fixWidget(_ id: String) -> String { "dashboard.widget.\(id).fix" }

        /// The widget editor sheet.
        public enum Editor {
            public static let sheet = "dashboard.editor"
            public static let title = "dashboard.editor.title"
            public static let kind = "dashboard.editor.kind"
            public static let connection = "dashboard.editor.connection"
            public static let database = "dashboard.editor.database"
            public static let collection = "dashboard.editor.collection"
            public static let query = "dashboard.editor.query"
            public static let limit = "dashboard.editor.limit"
            public static let mark = "dashboard.editor.mark"
            public static let x = "dashboard.editor.x"
            public static let y = "dashboard.editor.y"
            public static let series = "dashboard.editor.series"
            public static let columns = "dashboard.editor.columns"
            public static let field = "dashboard.editor.field"
            public static let unit = "dashboard.editor.unit"
            public static let text = "dashboard.editor.text"
            public static let width = "dashboard.editor.width"
            public static let height = "dashboard.editor.height"
            public static let problem = "dashboard.editor.problem"
            public static let save = "dashboard.editor.save"
            public static let cancel = "dashboard.editor.cancel"
            // The visual builder (DSH-08).
            public static let builderMode = "dashboard.editor.builderMode"
            public static let fields = "dashboard.editor.fields"
            public static let fieldSearch = "dashboard.editor.fieldSearch"
            public static let tab = "dashboard.editor.tab"
            public static let preview = "dashboard.editor.preview"
            public static let pipeline = "dashboard.editor.pipeline"
            public static let editAsQuery = "dashboard.editor.editAsQuery"
            public static let addFilter = "dashboard.editor.addFilter"
            public static let addValue = "dashboard.editor.addValue"
            public static let sort = "dashboard.editor.sort"
            public static let topN = "dashboard.editor.topN"
            public static let others = "dashboard.editor.others"
            public static func type(_ name: String) -> String { "dashboard.editor.type.\(name)" }
            public static func well(_ name: String) -> String { "dashboard.editor.well.\(name)" }
            public static func fieldRow(_ path: String) -> String { "dashboard.editor.fieldRow.\(path)" }
            public static func filter(_ index: Int) -> String { "dashboard.editor.filter.\(index)" }
        }
    }

    /// The `tallhorn://` prefill confirmation (MCP-15).
    public enum Link {
        public static let sheet = "link.sheet"
        public static let text = "link.text"
        public static let fillIn = "link.fillIn"
    }

    /// The agent approval panel (MCP-21).
    public enum Approval {
        public static let panel = "approval.panel"
        public static let deny = "approval.deny"
        public static let allowOnce = "approval.allowOnce"
        public static let allowTemporarily = "approval.allowTemporarily"
        public static let allowForSession = "approval.allowForSession"
        public static let operation = "approval.operation"
        public static let countdown = "approval.countdown"
    }

    public enum Agents {
        public static let resumePaused = "agents.resumePaused"
        public static let restoreDefaultPatterns = "agents.restoreDefaultPatterns"
        public static let pausedBanner = "agents.pausedBanner"
        public static let enable = "agents.enable"
        public static let address = "agents.address"
        public static let portMoved = "agents.portMoved"
        public static let dismissPortMove = "agents.dismissPortMove"
        public static let settings = "agents.settings"
        public static let showActivity = "agents.showActivity"
        public static let toolbar = "agents.toolbar"
        public static let feed = "agents.feed"
        public static let auditWindow = "agents.auditWindow"
        public static let connectClient = "agents.connectClient"
        public static let clientSetup = "agents.clientSetup"
        public static let clientPicker = "agents.clientPicker"
        public static let redactionPatterns = "agents.redactionPatterns"
        public static let consentSheet = "agents.consentSheet"
        public static let consentAllow = "agents.consentAllow"
        public static let consentCancel = "agents.consentCancel"
        public static let addToFile = "agents.addToFile"
        public static let createFile = "agents.createFile"
    }

    /// The check for a newer version: the app menu's command, the strip that answers it (UPD-01) and asks about daily
    /// checks, and their switch in Settings ▸ General (UPD-02).
    public enum Updates {
        public static let checkForUpdates = "updates.checkForUpdates"
        public static let banner = "updates.banner"
        public static let cancel = "updates.cancel"
        public static let later = "updates.later"
        public static let download = "updates.download"
        public static let tryAgain = "updates.tryAgain"
        public static let dismiss = "updates.dismiss"
        public static let checkDaily = "updates.checkDaily"
        public static let dontCheck = "updates.dontCheck"
        public static let settingsToggle = "updates.settingsToggle"
    }

    public enum Editor {
        public static let disclosure = "editor.disclosure"
        public static let fieldActions = "editor.fieldActions"
        public static let sheet = "editor.sheet"
        public static let mode = "editor.mode"
        public static let raw = "editor.raw"
        public static let tree = "editor.tree"
        public static let addField = "editor.addField"
        public static let changes = "editor.changes"
        public static let conflict = "editor.conflict"
        public static let problem = "editor.problem"
        public static let problemMessage = "editor.problemMessage"
        public static let save = "editor.save"
        public static let cancel = "editor.cancel"
        public static let locked = "editor.locked"
        public static let unlock = "editor.unlock"
        public static let loading = "editor.loading"
        public static let datePicker = "editor.datePicker"
    }

    /// Links to the privacy policy and terms of use (Settings ▸ Privacy, the agents' consent sheet).
    public enum Legal {
        public static let privacyPolicy = "legal.privacyPolicy"
        public static let termsOfUse = "legal.termsOfUse"
    }

    public enum Confirm {
        public static let sheet = "confirm.sheet"
        public static let typed = "confirm.typed"
        public static let warning = "confirm.warning"
        public static let confirm = "confirm.confirm"
        public static let cancel = "confirm.cancel"
    }

    public enum NewConnection {
        public static let testOutdated = "newConnection.test.outdated"
        public static let weakTLS = "newConnection.weakTLS"
        public static let agentLevel = "newConnection.agentLevel"
        public static let agentDatabaseScope = "newConnection.agentDatabaseScope"
        public static let agentDatabases = "newConnection.agentDatabases"
        public static let agentDatabasesProblem = "newConnection.agentDatabasesProblem"
        public static let chooseCAFile = "newConnection.chooseCAFile"
        public static let chooseClientCertificate = "newConnection.chooseClientCertificate"
        public static let sheet = "newConnection.sheet"
        public static let name = "newConnection.name"
        public static let uri = "newConnection.uri"
        public static let environment = "newConnection.environment"
        public static let validation = "newConnection.validation"
        public static let add = "newConnection.add"
        public static let cancel = "newConnection.cancel"
        public static let hosts = "newConnection.hosts"
        public static let srv = "newConnection.srv"
        public static let username = "newConnection.username"
        public static let password = "newConnection.password"
        public static let authSource = "newConnection.authSource"
        public static let tls = "newConnection.tls"
        public static let readOnly = "newConnection.readOnly"
        public static let folder = "newConnection.folder"
        public static let test = "newConnection.test"
        public static let section = "newConnection.section"
        public static let appName = "newConnection.appName"
        public static let connectTimeout = "newConnection.connectTimeout"
        public static let otherOptions = "newConnection.otherOptions"
        public static let directConnection = "newConnection.directConnection"
        public static let allowInvalidCertificates = "newConnection.allowInvalidCertificates"
        public static let allowInvalidHostNames = "newConnection.allowInvalidHostNames"
        public static let replicaSet = "newConnection.replicaSet"
        public static let color = "newConnection.color"
        public static let authMechanism = "newConnection.authMechanism"
        public static let readPreference = "newConnection.readPreference"
        public static let serverSelectionTimeout = "newConnection.serverSelectionTimeout"
        public static let socketTimeout = "newConnection.socketTimeout"
        public static let ignoredOptions = "newConnection.ignoredOptions"
        public static let testResults = "newConnection.testResults"
        public static func testStep(_ kind: String) -> String { "newConnection.testStep.\(kind)" }
        // SSH tunnel (CONN-16)
        public static let sshEnabled = "newConnection.ssh.enabled"
        public static let sshHost = "newConnection.ssh.host"
        public static let sshPort = "newConnection.ssh.port"
        public static let sshUsername = "newConnection.ssh.username"
        public static let sshAuthentication = "newConnection.ssh.authentication"
        public static let sshPassword = "newConnection.ssh.password"
        public static let sshPassphrase = "newConnection.ssh.passphrase"
        public static let sshChooseKey = "newConnection.ssh.chooseKey"
        public static let sshChooseConfig = "newConnection.ssh.chooseConfig"
        public static let sshForgetHostKey = "newConnection.ssh.forgetHostKey"
        public static let sshAllowInvalidHostNames = "newConnection.ssh.allowInvalidHostNames"
        public static let sshProblem = "newConnection.ssh.problem"
    }

    /// The question about an SSH server's host key (CONN-16).
    public enum HostKeyPrompt {
        public static let sheet = "hostKeyPrompt.sheet"
        public static let fingerprint = "hostKeyPrompt.fingerprint"
        public static let trust = "hostKeyPrompt.trust"
        public static let cancel = "hostKeyPrompt.cancel"
    }

    public enum Settings {
        public static let pageSize = "settings.pageSize"
        public static let timeLimit = "settings.timeLimit"
        public static let defaultView = "settings.defaultView"
        public static let autocomplete = "settings.autocomplete"
        public static let analyticsSettings = "settings.privacy.analyticsSettings"
        public static let privacy = "settings.privacy"
        public static let general = "settings.general"
        public static let dataFontSize = "settings.general.dataFontSize"
    }
}
