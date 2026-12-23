import AppKit
import MegaDBEngine
import SwiftUI
import UniformTypeIdentifiers

/// Main MegaDB window strictly implementing the Macloving translucent-frame window profile:
/// - Continuous NSVisualEffectView (.sidebar) translucent frame and fixed 228 pt sidebar
/// - Single opaque rounded content card (12 pt continuous corners, 12 pt top/right/bottom margin)
/// - Liquid Glass capsule TopBar inside the card
/// - Width-reserved HStack separating the table viewport from the rounded 18 pt Macloving Inspector
struct MainWindowView: View {
    @Bindable var store: WorkspaceStore
    @FocusState private var isSearchFocused: Bool
    @State private var searchDebounceTask: Task<Void, Never>?
    @State private var goToRowInput = ""
    @State private var exportFormat: ExportFormat = .csv
    @State private var exportSelectedOnly = false
    @State private var isDropTargeted = false

    var body: some View {
        let cardShape = RoundedRectangle(cornerRadius: Metrics.containerRadius, style: .continuous)

        HStack(spacing: 0) {
            SidebarView(store: store)

            contentCard
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MaclovingColors.containerFill, in: cardShape)
                .clipShape(cardShape)
                .shadow(color: .black.opacity(0.02), radius: 5, y: 1)
                .overlay {
                    if isDropTargeted {
                        cardShape
                            .stroke(MaclovingColors.accent, lineWidth: 2)
                            .padding(1)
                    }
                }
                .padding([.top, .trailing, .bottom], Metrics.containerMargin)
        }
        .ignoresSafeArea()
        .containerBackground(for: .window) {
            WindowMaterial()
        }
        .frame(minWidth: Metrics.minimumWindowWidth, minHeight: Metrics.minimumWindowHeight)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleFileDrop(providers: providers)
        }
        .onReceive(NotificationCenter.default.publisher(for: .megadbFocusSearch)) { _ in
            isSearchFocused = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .megadbOpenFile)) { _ in
            store.presentOpenPanel()
        }
        .onReceive(NotificationCenter.default.publisher(for: .megadbOpenSample)) { _ in
            Task { await store.openSampleDataset() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .megadbGoToRow)) { _ in
            if store.activeTab != nil {
                goToRowInput = ""
                store.isShowingGoToRow = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .megadbExport)) { _ in
            if store.activeTab != nil {
                exportSelectedOnly = !(store.activeTab?.selectedRowIndexes.isEmpty ?? true)
                store.isShowingExportSheet = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .megadbToggleInspector)) { _ in
            withAnimation(.snappy(duration: 0.18)) {
                store.isInspectorVisible.toggle()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .megadbToggleSQL)) { _ in
            guard let tab = store.activeTab, let src = store.activeSource, src.capabilities.supportsSQLConsole else { return }
            tab.viewMode = (tab.viewMode == .sql) ? .table : .sql
        }
        .onReceive(NotificationCenter.default.publisher(for: .megadbSaveEdits)) { _ in
            if let tab = store.activeTab, tab.pendingCSVEdits > 0 {
                Task { await store.savePendingCSVEdits(for: tab) }
            }
        }
        .sheet(isPresented: $store.isShowingGoToRow) {
            goToRowSheet
        }
        .sheet(isPresented: $store.isShowingExportSheet) {
            exportSheet
        }
        .sheet(isPresented: $store.isShowingCSVOptions) {
            csvOptionsSheet
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("megadb.mainWindow")
    }

    // MARK: - Opaque Content Card

    private var contentCard: some View {
        VStack(spacing: 0) {
            topBar

            if store.tabs.count > 1 {
                documentTabStrip
                Divider()
            }

            if let banner = store.bannerError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(MaclovingColors.statusOrange)
                    Text(banner)
                        .font(MaclovingType.subheadline)
                        .lineLimit(2)
                    Spacer()
                    Button("Dismiss") { store.bannerError = nil }
                        .buttonStyle(.borderless)
                        .font(MaclovingType.subheadlineSemibold)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(MaclovingColors.statusOrange.opacity(0.12))
                Divider()
            }

            // Width-reserved table + resizable inspector boundary (Macloving Section 6)
            HStack(spacing: 0) {
                mainPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if store.isInspectorVisible {
                    InspectorResizeGutter(inspectorWidth: $store.inspectorWidth)

                    InspectorPanelView(store: store, tab: store.activeTab, source: store.activeSource, width: store.inspectorWidth)
                        .padding(.trailing, Metrics.inspectorOuterInset)
                        .padding(.top, 4)
                        .padding(.bottom, Metrics.inspectorOuterInset)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay(alignment: .bottom) {
            if let toast = store.toastMessage {
                Text(toast)
                    .font(MaclovingType.subheadlineSemibold)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.bottom, 38)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(.snappy(duration: 0.18), value: store.toastMessage)
    }

    // MARK: - Top Bar

    private var topBar: some View {
        TopBar {
            if let tab = store.activeTab, let source = store.activeSource {
                VStack(alignment: .leading, spacing: 1) {
                    Text(tab.table.displayName)
                        .font(MaclovingType.headline)
                        .lineLimit(1)
                    Text("\(source.displayName) · \(tab.totalRowCount.formatted()) rows")
                        .font(MaclovingType.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(minWidth: 120, alignment: .leading)

                let modes = availableModes(for: source)
                if modes.count > 1 {
                    CapsuleSegmentedControl(
                        options: modes,
                        selection: Binding(
                            get: { tab.viewMode },
                            set: { newMode in
                                tab.viewMode = newMode
                                if newMode == .rawSQL && tab.rawSQLText.isEmpty {
                                    Task { await store.loadNextRawSQLChunk(tab: tab, source: source) }
                                }
                            }
                        ),
                        trackHeight: Metrics.barControlHeight,
                        inset: 3,
                        useGlassTrack: true
                    ) { mode in
                        (symbol: nil, title: mode.rawValue, help: "Switch to \(mode.rawValue) view")
                    }
                    .frame(width: CGFloat(modes.count) * 76)
                }
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    Text("MegaDB")
                        .font(MaclovingType.headline)
                    Text("Ready for CSV, SQLite, DuckDB, Parquet, SQL, JSON, and Excel")
                        .font(MaclovingType.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if let tab = store.activeTab, let source = store.activeSource {
                if tab.viewMode == .sql {
                    Button {
                        Task { await store.runSQL(for: tab) }
                    } label: {
                        Label("Run", systemImage: "play.fill")
                            .font(MaclovingType.headline)
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
                    .frame(height: Metrics.barControlHeight)
                    .help("Run SQL query (⌘↩)")
                }

                BarGroup {
                    if tab.viewMode == .table {
                        Button {
                            withAnimation(.snappy(duration: 0.16)) {
                                tab.isFilterBarVisible.toggle()
                                if tab.isFilterBarVisible && tab.queryState.filters.isEmpty {
                                    store.addFilter(for: tab)
                                }
                            }
                        } label: {
                            Image(systemName: tab.queryState.activeFilters.isEmpty
                                  ? "line.3.horizontal.decrease.circle"
                                  : "line.3.horizontal.decrease.circle.fill")
                        }
                        .buttonStyle(BarButtonStyle(isActive: tab.isFilterBarVisible || !tab.queryState.activeFilters.isEmpty))
                        .help("Filter rows")
                        .accessibilityLabel("Filter rows")

                        Button {
                            goToRowInput = ""
                            store.isShowingGoToRow = true
                        } label: {
                            Image(systemName: "arrow.down.to.line")
                        }
                        .buttonStyle(BarButtonStyle())
                        .help("Go to row (⌘G)")
                        .accessibilityLabel("Go to row")

                        if source.capabilities.supportsRowInsertDelete {
                            Button {
                                Task { await store.insertRow(for: tab) }
                            } label: {
                                Image(systemName: "plus")
                            }
                            .buttonStyle(BarButtonStyle())
                            .help("Add new row")
                            .accessibilityLabel("Add new row")
                        }

                        if source.capabilities.supportsCSVOptions {
                            Button {
                                store.isShowingCSVOptions = true
                            } label: {
                                Image(systemName: "slider.horizontal.3")
                            }
                            .buttonStyle(BarButtonStyle())
                            .help("CSV delimiter & encoding options")
                            .accessibilityLabel("CSV parse options")
                        }
                    }

                    Button {
                        exportSelectedOnly = !tab.selectedRowIndexes.isEmpty
                        store.isShowingExportSheet = true
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .buttonStyle(BarButtonStyle())
                    .help("Export data (⇧⌘E)")
                    .accessibilityLabel("Export data")

                    Button {
                        withAnimation(.snappy(duration: 0.18)) {
                            store.isInspectorVisible.toggle()
                        }
                    } label: {
                        Image(systemName: "sidebar.right")
                    }
                    .buttonStyle(BarButtonStyle(isActive: store.isInspectorVisible))
                    .help("Toggle inspector (⌥⌘I)")
                    .accessibilityLabel("Toggle inspector")
                }

                if tab.viewMode == .table {
                    BarSearchField(
                        text: Binding(
                            get: { tab.queryState.searchText },
                            set: { newValue in
                                tab.queryState.searchText = newValue
                                searchDebounceTask?.cancel()
                                searchDebounceTask = Task {
                                    try? await Task.sleep(for: .milliseconds(220))
                                    guard !Task.isCancelled else { return }
                                    store.applyCurrentQuery(for: tab)
                                }
                            }
                        ),
                        prompt: "Search table…",
                        focus: $isSearchFocused
                    )
                }
            }
        }
    }

    private func availableModes(for source: OpenedSource) -> [WorkspaceViewMode] {
        var modes: [WorkspaceViewMode] = [.table]
        if source.capabilities.supportsSQLConsole { modes.append(.sql) }
        if source.capabilities.supportsRawSQLView { modes.append(.rawSQL) }
        return modes
    }

    // MARK: - Inner Tab Strip

    private var documentTabStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(store.tabs) { tab in
                    let isActive = tab.id == store.activeTab?.id
                    HStack(spacing: 6) {
                        Image(systemName: tab.table.kind.symbolName)
                            .font(.system(size: 11))
                            .foregroundStyle(isActive ? MaclovingColors.accent : .secondary)
                        Text(tab.table.displayName)
                            .font(isActive ? MaclovingType.headline : MaclovingType.subheadline)
                            .lineLimit(1)
                        Button {
                            store.closeTab(tab)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Close \(tab.table.displayName)")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        isActive ? MaclovingColors.accent.opacity(0.14) : MaclovingColors.hoverFill.opacity(0.3),
                        in: Capsule()
                    )
                    .onTapGesture {
                        store.activeTabID = tab.id
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
        }
    }

    // MARK: - Main Workspace Pane

    @ViewBuilder
    private var mainPane: some View {
        if let tab = store.activeTab, let source = store.activeSource {
            switch tab.viewMode {
            case .table:
                TableWorkspaceView(tab: tab, store: store, source: source)
            case .sql:
                SQLConsoleView(tab: tab, store: store, source: source)
            case .rawSQL:
                RawSQLViewerView(tab: tab, store: store, source: source)
            }
        } else {
            welcomeEmptyPane
        }
    }

    private var welcomeEmptyPane: some View {
        VStack(spacing: 16) {
            Image(systemName: "tablecells.badge.ellipsis")
                .font(.system(size: 38))
                .foregroundStyle(.tertiary)

            VStack(spacing: 6) {
                Text("Open a Database or Massive CSV")
                    .font(MaclovingType.title3)
                Text("Drop any CSV, TSV, SQLite, DuckDB, Parquet, SQL dump, JSON, JSONL, or Excel file here. Files up to 50 GB open instantly with bounded memory.")
                    .font(MaclovingType.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }

            HStack(spacing: 10) {
                Button("Open File…") {
                    store.presentOpenPanel()
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)

                Button("Open Sample Database") {
                    Task { await store.openSampleDataset() }
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }

    // MARK: - Sheets

    private var goToRowSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Go to Row")
                .font(MaclovingType.title3)
            Text("Enter a row number between 1 and \((store.activeTab?.totalRowCount ?? 0).formatted()).")
                .font(MaclovingType.subheadline)
                .foregroundStyle(.secondary)
            TextField("Row number", text: $goToRowInput)
                .textFieldStyle(.roundedBorder)
                .onSubmit { performGoToRow() }
            HStack {
                Spacer()
                Button("Cancel") { store.isShowingGoToRow = false }
                    .keyboardShortcut(.cancelAction)
                Button("Jump") { performGoToRow() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 320)
    }

    private func performGoToRow() {
        defer { store.isShowingGoToRow = false }
        guard let tab = store.activeTab,
              let parsed = Int(goToRowInput.filter(\.isNumber)),
              parsed >= 1 else { return }
        store.jumpToGlobalRow(parsed - 1, for: tab)
    }

    private var exportSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Export Data")
                .font(MaclovingType.title3)

            if let tab = store.activeTab {
                Form {
                    Picker("Format", selection: $exportFormat) {
                        ForEach(ExportFormat.allCases) { fmt in
                            Text(fmt.rawValue).tag(fmt)
                        }
                    }
                    Toggle(
                        "Selected rows only (\(tab.selectedRowIndexes.count.formatted()))",
                        isOn: $exportSelectedOnly
                    )
                    .disabled(tab.selectedRowIndexes.isEmpty)
                }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
                .frame(height: 118)

                HStack {
                    Text(exportSelectedOnly
                         ? "\(tab.selectedRowIndexes.count.formatted()) rows will be exported."
                         : "\(tab.totalRowCount.formatted()) rows will be streamed.")
                        .font(MaclovingType.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { store.isShowingExportSheet = false }
                        .keyboardShortcut(.cancelAction)
                    Button("Export…") {
                        store.isShowingExportSheet = false
                        Task { await store.exportData(format: exportFormat, selectedRowsOnly: exportSelectedOnly, for: tab) }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 400)
    }

    @ViewBuilder
    private var csvOptionsSheet: some View {
        if let tab = store.activeTab, let opts = tab.csvOptions {
            CSVOptionsEditorSheet(initial: opts) { updated in
                store.isShowingCSVOptions = false
                Task { await store.updateCSVOptions(updated, for: tab) }
            } onCancel: {
                store.isShowingCSVOptions = false
            }
        } else {
            EmptyView()
        }
    }

    private func handleFileDrop(providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            accepted = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let direct = item as? URL {
                    url = direct
                } else {
                    url = nil
                }
                guard let url else { return }
                Task { @MainActor in
                    await store.openFile(url: url)
                }
            }
        }
        return accepted
    }
}

private struct InspectorResizeGutter: View {
    @Binding var inspectorWidth: CGFloat
    @State private var dragStartWidth: CGFloat?
    @State private var isHovering = false

    var body: some View {
        Rectangle()
            .fill(.clear)
            .frame(width: Metrics.inspectorGutter)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .onHover { hovering in
                isHovering = hovering
                if hovering {
                    NSCursor.resizeLeftRight.push()
                } else {
                    NSCursor.pop()
                }
            }
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        let base = dragStartWidth ?? inspectorWidth
                        if dragStartWidth == nil { dragStartWidth = base }
                        let proposed = base - value.translation.width
                        inspectorWidth = min(max(proposed, 260), 460)
                    }
                    .onEnded { _ in
                        dragStartWidth = nil
                    }
            )
            .help("Drag to resize inspector")
    }
}

private struct CSVOptionsEditorSheet: View {
    @State private var encoding: TextEncodingOption
    @State private var delimiter: UInt8
    @State private var hasHeader: Bool
    let onApply: (CSVParseOptions) -> Void
    let onCancel: () -> Void

    init(initial: CSVParseOptions, onApply: @escaping (CSVParseOptions) -> Void, onCancel: @escaping () -> Void) {
        _encoding = State(initialValue: initial.encoding)
        _delimiter = State(initialValue: initial.delimiter)
        _hasHeader = State(initialValue: initial.hasHeaderRow)
        self.onApply = onApply
        self.onCancel = onCancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("CSV & Delimited Text Options")
                .font(MaclovingType.title3)

            Form {
                Picker("Text Encoding", selection: $encoding) {
                    ForEach(TextEncodingOption.allCases) { enc in
                        Text(enc.rawValue).tag(enc)
                    }
                }
                Picker("Delimiter", selection: $delimiter) {
                    Text("Comma (,)").tag(UInt8(ascii: ","))
                    Text("Tab (\\t)").tag(UInt8(ascii: "\t"))
                    Text("Semicolon (;)").tag(UInt8(ascii: ";"))
                    Text("Pipe (|)").tag(UInt8(ascii: "|"))
                }
                Toggle("First row contains column headers", isOn: $hasHeader)
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .frame(height: 155)

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Apply & Re-index") {
                    onApply(CSVParseOptions(delimiter: delimiter, quote: UInt8(ascii: "\""), hasHeaderRow: hasHeader, encoding: encoding))
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 400)
    }
}
