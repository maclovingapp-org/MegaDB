import MaclovingAbout
import MaclovingKit
import MaclovingOnboarding
import SwiftUI

enum SettingsCategory: String, CaseIterable, Identifiable {
    case general = "General"
    case table = "Table"
    case csvImport = "CSV & Import"
    case sqlEngine = "SQL & Engine"
    case shortcuts = "Shortcuts"
    case about = "About"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .table: return "tablecells"
        case .csvImport: return "doc.text"
        case .sqlEngine: return "terminal"
        case .shortcuts: return "keyboard"
        case .about: return "info.circle"
        }
    }

    var searchKeywords: [String] {
        switch self {
        case .general: return ["recent", "files", "delete", "confirm", "welcome", "onboarding", "updates"]
        case .table: return ["font", "size", "row", "numbers", "alternating", "monospace", "stats", "inspector"]
        case .csvImport: return ["csv", "tsv", "header", "encoding", "delimiter", "50gb", "batch"]
        case .sqlEngine: return ["sql", "duckdb", "sqlite", "limit", "rows", "query"]
        case .shortcuts: return ["keyboard", "find", "go to row", "export", "inspector", "run"]
        case .about: return ["version", "macloving", "license", "website", "support", "privacy"]
        }
    }
}

/// Required Macloving Settings window structure (Section 6):
/// - Persistent compact left category navigation with working search (no floating toggle, no oversized header)
/// - Leading-aligned compact page title
/// - Grouped native controls in the right content pane with bottom-trailing Restore Defaults footer
struct SettingsWindowView: View {
    @Bindable var settings = AppSettingsStore.shared
    let macloving: Macloving

    @State private var selectedCategory: SettingsCategory = .general
    @State private var searchText: String = ""

    private var filteredCategories: [SettingsCategory] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return SettingsCategory.allCases }
        return SettingsCategory.allCases.filter { cat in
            cat.rawValue.lowercased().contains(q) ||
            cat.searchKeywords.contains(where: { $0.contains(q) })
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            settingsSidebar
            Divider()
            settingsDetailPane
        }
        .frame(width: 720, height: 500)
        .onChange(of: searchText) { _, _ in
            if !filteredCategories.contains(selectedCategory), let first = filteredCategories.first {
                selectedCategory = first
            }
        }
    }

    // MARK: - Persistent Compact Category Sidebar

    private var settingsSidebar: some View {
        VStack(spacing: 0) {
            // Working Settings search field
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                TextField("Search Settings", text: $searchText)
                    .font(MaclovingType.body)
                    .textFieldStyle(.plain)
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear settings search")
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(MaclovingColors.hoverFill.opacity(0.45), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .padding(.horizontal, Metrics.sidebarHorizontalInset)
            .padding(.top, 14)
            .padding(.bottom, 10)

            ScrollView(.vertical) {
                if filteredCategories.isEmpty {
                    Text("No matching settings")
                        .font(MaclovingType.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.top, 20)
                } else {
                    VStack(spacing: 2) {
                        ForEach(filteredCategories) { category in
                            CompactSidebarRow(
                                symbol: category.symbol,
                                title: category.rawValue,
                                isSelected: selectedCategory == category
                            ) {
                                selectedCategory = category
                            }
                        }
                    }
                    .padding(.horizontal, Metrics.sidebarHorizontalInset)
                    .padding(.bottom, 12)
                }
            }
        }
        .frame(width: 204)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Right Content Pane

    private var settingsDetailPane: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 18) {
                    Text(selectedCategory.rawValue)
                        .font(MaclovingType.title3)
                        .padding(.bottom, 2)

                    switch selectedCategory {
                    case .general: generalPane
                    case .table: tablePane
                    case .csvImport: csvPane
                    case .sqlEngine: sqlPane
                    case .shortcuts: shortcutsPane
                    case .about: aboutPane
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 20)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if selectedCategory != .shortcuts && selectedCategory != .about {
                Divider()
                HStack {
                    Spacer()
                    Button("Restore Defaults") {
                        settings.restoreDefaults()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MaclovingColors.containerFill)
    }

    // MARK: - Category Panes

    private var generalPane: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsGroup(title: "Workspace") {
                settingsRow(title: "Remember recent files", detail: "Keep recently opened files in the sidebar.") {
                    Toggle("", isOn: $settings.rememberRecentFiles)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                Divider()
                settingsRow(title: "Confirm before deleting rows", detail: "Ask before deleting rows from SQLite or DuckDB.") {
                    Toggle("", isOn: $settings.confirmBeforeRowDelete)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
            }

            settingsGroup(title: "Welcome & Updates") {
                settingsRow(title: "Welcome guide", detail: "Reopen the MegaDB introduction anytime.") {
                    Button("Show Welcome") {
                        MaclovingOnboarding.show(pages: MegaDBOnboarding.pages)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Divider()
                settingsRow(title: "Software updates", detail: "Check macloving.app for newer releases.") {
                    Button("Check for Updates…") {
                        macloving.updates.checkForUpdates()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    private var tablePane: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsGroup(title: "Display") {
                settingsRow(title: "Show row numbers", detail: "Display a leading row-number column in data tables.") {
                    Toggle("", isOn: $settings.showRowNumbers)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                Divider()
                settingsRow(title: "Alternating row backgrounds", detail: "Shade alternate table rows for easier scanning.") {
                    Toggle("", isOn: $settings.alternatingRowBackgrounds)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                Divider()
                settingsRow(title: "Monospaced table cells", detail: "Use a fixed-width font for all table values.") {
                    Toggle("", isOn: $settings.monospaceCells)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                Divider()
                settingsRow(title: "Table font size", detail: "Applies to data rows without changing interface chrome.") {
                    HStack(spacing: 8) {
                        Text("\(String(format: "%.1f", settings.defaultTableFontSize)) pt")
                            .font(MaclovingType.body)
                            .monospacedDigit()
                            .frame(width: 46, alignment: .trailing)
                        Stepper("", value: $settings.defaultTableFontSize, in: 10.5...16.0, step: 0.5)
                            .labelsHidden()
                    }
                }
            }

            settingsGroup(title: "Inspector") {
                settingsRow(title: "Auto-compute column statistics", detail: "Calculate summary metrics automatically when viewing the Stats tab.") {
                    Toggle("", isOn: $settings.autoComputeStatsOnInspect)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
            }
        }
    }

    private var csvPane: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsGroup(title: "Delimited Files (CSV / TSV)") {
                settingsRow(title: "Assume header row by default", detail: "Used as fallback when auto-detection is ambiguous.") {
                    Toggle("", isOn: $settings.defaultCSVHasHeader)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                Divider()
                settingsRow(title: "Virtualized page batch size", detail: "Number of rows fetched per disk read window.") {
                    Picker("", selection: $settings.defaultPageBatchSize) {
                        Text("128 rows").tag(128)
                        Text("256 rows").tag(256)
                        Text("512 rows").tag(512)
                    }
                    .labelsHidden()
                    .frame(width: 120)
                }
            }
        }
    }

    private var sqlPane: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsGroup(title: "Query Execution") {
                settingsRow(title: "Maximum rows per SQL result", detail: "Protects memory when running unbounded SELECT statements.") {
                    Picker("", selection: $settings.sqlResultRowLimit) {
                        Text("10,000 rows").tag(10_000)
                        Text("50,000 rows").tag(50_000)
                        Text("250,000 rows").tag(250_000)
                    }
                    .labelsHidden()
                    .frame(width: 140)
                }
            }
        }
    }

    private var shortcutsPane: some View {
        settingsGroup(title: "Keyboard Shortcuts") {
            shortcutRow("Open File", keys: "⌘O")
            Divider()
            shortcutRow("Find in Table", keys: "⌘F")
            Divider()
            shortcutRow("Go to Row", keys: "⌘G")
            Divider()
            shortcutRow("Toggle SQL Console", keys: "⌥⌘S")
            Divider()
            shortcutRow("Run SQL Query", keys: "⌘↩")
            Divider()
            shortcutRow("Toggle Inspector", keys: "⌥⌘I")
            Divider()
            shortcutRow("Export Data", keys: "⇧⌘E")
            Divider()
            shortcutRow("Copy Cell / Copy Row", keys: "⌘C / ⇧⌘C")
        }
    }

    private var aboutPane: some View {
        let marketingVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.00"
        return VStack(alignment: .leading, spacing: 14) {
            settingsGroup(title: "MegaDB") {
                settingsRow(title: "Version", detail: MaclovingAbout.copyright) {
                    Text("Version \(marketingVersion)")
                        .font(MaclovingType.body)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Divider()
                settingsRow(title: "About Window", detail: "Open the standard Macloving About panel with links and legal details.") {
                    Button("Open About MegaDB") {
                        MaclovingAbout.show()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - Grouped Form Building Blocks

    private func settingsGroup<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(MaclovingType.subheadlineSemibold)
                .foregroundStyle(.secondary)
            VStack(spacing: 0) {
                content()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Color(nsColor: .windowBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(MaclovingColors.hairline.opacity(0.6), lineWidth: 1)
            )
        }
    }

    private func settingsRow<Control: View>(
        title: String,
        detail: String? = nil,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(MaclovingType.body)
                if let detail {
                    Text(detail)
                        .font(MaclovingType.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            control()
        }
        .padding(.vertical, 8)
    }

    private func shortcutRow(_ title: String, keys: String) -> some View {
        HStack {
            Text(title)
                .font(MaclovingType.body)
            Spacer()
            Text(keys)
                .font(MaclovingType.monoBody)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(MaclovingColors.hoverFill.opacity(0.5), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .padding(.vertical, 7)
    }
}
