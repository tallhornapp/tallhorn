import BisonAXID
import BisonFeatures
import SuiteDesign
import SwiftUI

/// The Settings window (⌘,): General, Agents (when the host offers them) and Privacy (SPEC §4.8).
public struct SettingsRoot: View {
    let agents: AgentsHost?
    let updates: UpdatesModel?

    /// - Parameter updates: nil in a build that has no update check, whose General pane then says nothing about one.
    public init(agents: AgentsHost? = nil, updates: UpdatesModel? = nil) {
        self.agents = agents
        self.updates = updates
    }

    public var body: some View {
        TabView {
            Tab(String(localized: "settingsRoot.general", defaultValue: "General"), systemImage: "gearshape") {
                GeneralSettingsPane(updates: updates)
                    .frame(height: SettingsLayout.generalHeight(showsUpdates: updates != nil))
            }
            if let agents {
                Tab(String(localized: "common.agents", defaultValue: "Agents"), systemImage: "sparkles") {
                    AgentsSettingsPane(agents: agents).frame(height: SettingsLayout.agentsHeight)
                }
            }
            Tab(String(localized: "settingsRoot.privacy", defaultValue: "Privacy"), systemImage: "hand.raised") {
                PrivacySettingsPane().frame(height: SettingsLayout.privacyHeight)
            }
        }
        .scenePadding()
        .frame(width: SettingsLayout.width)
    }
}

/// The Settings window's size per pane. The window takes each pane's height, so a long pane (Agents) gets room for
/// its sections and for the sheets it shows, which stay inside the window: a sheet larger than its window hung off
/// its edges, and the Agents pane cut "Safety" in half at the General pane's height (App Review, Guideline 4).
enum SettingsLayout {
    static let width: CGFloat = 600
    /// General without its Updates section, as a build with no update check shows it.
    static let generalHeight: CGFloat = 330
    /// What the Updates section adds to General: its title, its switch and four lines under it. English takes two of
    /// them and a language half as long again three, which leaves room for scripts with taller lines.
    static let updatesHeight: CGFloat = 160
    static let agentsHeight: CGFloat = 600
    static let privacyHeight: CGFloat = 260
    /// Room a sheet leaves to its window's edges.
    static let sheetMargin: CGFloat = 20
    /// The widest sheet the Settings window holds.
    static var sheetWidth: CGFloat { width - 2 * sheetMargin }

    static func generalHeight(showsUpdates: Bool) -> CGFloat {
        showsUpdates ? generalHeight + updatesHeight : generalHeight
    }
}

struct GeneralSettingsPane: View {
    let updates: UpdatesModel?
    @AppStorage(PreferenceKey.dataFontSize) private var dataFontPoints: Double = Double(DataFontSize.default.points)
    @AppStorage(PreferenceKey.pageSize) private var pageSize = QueryDefaults().pageSize
    @AppStorage(PreferenceKey.queryTimeLimitSeconds) private var timeLimit = QueryDefaults().timeLimitSeconds
    @AppStorage(PreferenceKey.defaultView) private var defaultView = QueryDefaults().viewMode
    @AppStorage(PreferenceKey.autocomplete) private var autocomplete = true

    init(updates: UpdatesModel? = nil) {
        self.updates = updates
    }

    var body: some View {
        Form {
            Section(String(localized: "settingsRoot.documents", defaultValue: "Documents")) {
                Picker(
                    String(localized: "settingsRoot.defaultView", defaultValue: "Show documents as"),
                    selection: $defaultView
                ) {
                    ForEach(DocumentsViewMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .help(
                    String(
                        localized: "settingsRoot.defaultViewHelp",
                        defaultValue: "How a collection's documents show when you open it.")
                )
                .accessibilityIdentifier(AXID.Settings.defaultView)
                Picker(
                    String(localized: "settingsRoot.documentsPerPage", defaultValue: "Documents per page"),
                    selection: $pageSize
                ) {
                    ForEach(QueryDefaults.pageSizes, id: \.self) { Text("\($0)").tag($0) }
                }
                .accessibilityIdentifier(AXID.Settings.pageSize)
                Picker(
                    String(localized: "settingsRoot.queryTimeLimit", defaultValue: "Query time limit"),
                    selection: $timeLimit
                ) {
                    ForEach(QueryDefaults.timeLimits, id: \.self) { seconds in
                        Text(Duration.seconds(seconds).formatted(.units(allowed: [.minutes, .seconds], width: .wide)))
                            .tag(seconds)
                    }
                }
                .help(
                    String(
                        localized: "settingsRoot.theServerStopsQueries",
                        defaultValue:
                            "The server stops queries that run longer (maxTimeMS). You can always cancel sooner."
                    )
                )
                .accessibilityIdentifier(AXID.Settings.timeLimit)
            }
            Section(String(localized: "settingsRoot.editor", defaultValue: "Editor")) {
                LabeledContent(String(localized: "settingsRoot.dataFontSize", defaultValue: "Data font size")) {
                    Stepper(value: fontSizeBinding, in: DataFontSize.range, step: 1) {
                        Text(fontSizeText)
                            .font(Typography.data(DataFontSize(CGFloat(dataFontPoints))))
                            .monospacedDigit()
                    }
                    // The stepper's own value is its step count (QA F-M1-2: VoiceOver read "0").
                    .accessibilityLabel(String(localized: "settingsRoot.dataFontSize", defaultValue: "Data font size"))
                    .accessibilityValue(fontSizeText)
                    .accessibilityIdentifier(AXID.Settings.dataFontSize)
                }
                Toggle(
                    String(
                        localized: "settingsRoot.autocomplete",
                        defaultValue: "Suggest field names and operators while typing"),
                    isOn: $autocomplete
                )
                .help(
                    String(
                        localized: "settingsRoot.autocompleteHelp",
                        defaultValue: "In the query bar and the pipeline editor.")
                )
                .accessibilityIdentifier(AXID.Settings.autocomplete)
            }
            if let updates { UpdatesSettingsSection(updates: updates) }
        }
        .formStyle(.grouped)
        .accessibilityContainer(
            AXID.Settings.general, label: String(localized: "settingsRoot.general", defaultValue: "General"))
    }

    private var fontSizeText: String {
        String(localized: "settingsRoot.pt", defaultValue: "\(Int(dataFontPoints)) pt")
    }

    private var fontSizeBinding: Binding<CGFloat> {
        Binding(
            get: { DataFontSize(CGFloat(dataFontPoints)).points },
            set: { dataFontPoints = Double(DataFontSize($0).points) }
        )
    }
}

/// Daily checks for a newer version (UPD-02). The switch is the model's own answer, never a copy of its saved key: the
/// model checks at once when it's turned on, and stops checking when it's turned off.
private struct UpdatesSettingsSection: View {
    @Bindable var updates: UpdatesModel

    var body: some View {
        let title = String(localized: "updates.dailyCheckSwitch", defaultValue: "Check for new versions once a day")
        Section {
            Toggle(title, isOn: $updates.checksDaily)
                // A grouped form makes the title an element of its own, so the switch gets its name here.
                .accessibilityLabel(title)
                .accessibilityIdentifier(AXID.Updates.settingsToggle)
        } header: {
            Text(String(localized: "updates.section", defaultValue: "Updates"))
        } footer: {
            Text(UpdateBanner.dailyCheckExplanation).foregroundStyle(.secondary)
        }
    }
}

/// What Bison collects: nothing. There's no crash reporter of its own (QA F-M1-3: a switch for one did nothing);
/// macOS passes crash reports on only if the person shares them with app developers.
struct PrivacySettingsPane: View {
    static let analyticsSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Analytics")

    var body: some View {
        Form {
            Section {
                Text(
                    String(
                        localized: "settingsRoot.collectsNoUsageData",
                        defaultValue: "Tallhorn collects no analytics or usage data."
                    )
                )
                Text(
                    String(
                        localized: "settingsRoot.crashReportsBySystem",
                        defaultValue:
                            "If Tallhorn crashes, macOS passes the crash report on only when you share crash data with app developers in Privacy & Security ▸ Analytics & Improvements."
                    )
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                if let url = Self.analyticsSettingsURL {
                    Link(
                        String(
                            localized: "settingsRoot.openAnalyticsSettings",
                            defaultValue: "Open Analytics & Improvements Settings…"),
                        destination: url
                    )
                    .accessibilityIdentifier(AXID.Settings.analyticsSettings)
                }
            }
            // The full policy and the terms on Bison's website.
            Section {
                if let privacy = BisonLinks.privacyPolicy {
                    Link(LegalLinks.privacyPolicyTitle, destination: privacy)
                        .accessibilityIdentifier(AXID.Legal.privacyPolicy)
                }
                if let terms = BisonLinks.termsOfUse {
                    Link(LegalLinks.termsOfUseTitle, destination: terms)
                        .accessibilityIdentifier(AXID.Legal.termsOfUse)
                }
            }
        }
        .formStyle(.grouped)
        .accessibilityContainer(
            AXID.Settings.privacy, label: String(localized: "settingsRoot.privacy", defaultValue: "Privacy"))
    }
}
