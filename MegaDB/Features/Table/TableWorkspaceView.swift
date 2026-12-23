import MegaDBEngine
import SwiftUI

/// Hosts the filter bar, 120 Hz virtualized table grid with state-driven horizontal edge fades,
/// and the table-owned bottom status bar (including virtual window paging for >100K-row / 50 GB tables).
struct TableWorkspaceView: View {
    @Bindable var tab: WorkspaceTab
    @Bindable var store: WorkspaceStore
    let source: OpenedSource

    @State private var horizontalOverflow = HorizontalOverflowState()
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        VStack(spacing: 0) {
            Divider().opacity(0.65)

            if tab.isFilterBarVisible {
                FilterBarView(tab: tab, store: store)
                Divider()
            }

            if let error = tab.errorMessage {
                errorState(error)
            } else if tab.columns.isEmpty && !source.indexingProgress.isComplete {
                loadingState
            } else if tab.columns.isEmpty {
                emptyTableState
            } else {
                ZStack {
                    MegaTableView(
                        tab: tab,
                        store: store,
                        isEditable: source.capabilities.supportsInlineEdit,
                        showRowNumbers: store.settings.showRowNumbers,
                        alternatingRows: store.settings.alternatingRowBackgrounds,
                        monospaceCells: store.settings.monospaceCells,
                        fontSize: store.settings.defaultTableFontSize,
                        structuralRevision: tab.structuralRevision,
                        rowCountRevision: tab.rowCountRevision,
                        pageLoadRevision: tab.pageLoadRevision,
                        selectionRevision: tab.selectionRevision,
                        horizontalOverflow: $horizontalOverflow
                    )

                    if !reduceTransparency && colorSchemeContrast != .increased {
                        horizontalEdgeFades
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()
            tableStatusBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - State-Driven Horizontal Edge Fades

    private var horizontalEdgeFades: some View {
        HStack(spacing: 0) {
            if horizontalOverflow.showLeadingFade {
                LinearGradient(
                    colors: [MaclovingColors.containerFill, MaclovingColors.containerFill.opacity(0)],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: Metrics.tableEdgeFadeWidth)
                .transition(.opacity)
            }
            Spacer(minLength: 0)
            if horizontalOverflow.showTrailingFade {
                LinearGradient(
                    colors: [MaclovingColors.containerFill.opacity(0), MaclovingColors.containerFill],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: Metrics.tableEdgeFadeWidth)
                .transition(.opacity)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .animation(.easeOut(duration: 0.14), value: horizontalOverflow)
    }

    // MARK: - Table-Owned Bottom Status Bar

    private var tableStatusBar: some View {
        HStack(spacing: 10) {
            // Row & column count (tabular digits; `~` prefix while estimating)
            HStack(spacing: 6) {
                let prefix = tab.isRowCountExact ? "" : "~"
                Text("\(prefix)\(tab.totalRowCount.formatted()) rows")
                    .font(MaclovingType.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Text("·")
                    .font(MaclovingType.subheadline)
                    .foregroundStyle(.tertiary)
                Text("\(tab.columns.count.formatted()) columns")
                    .font(MaclovingType.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                if !tab.selectedRowIndexes.isEmpty {
                    Text("·")
                        .font(MaclovingType.subheadline)
                        .foregroundStyle(.tertiary)
                    Text("\(tab.selectedRowIndexes.count.formatted()) selected")
                        .font(MaclovingType.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(MaclovingColors.accent)
                }
            }

            // Virtual window pager (appears cleanly when > 100,000 rows so 50 GB tables scroll at 120 Hz)
            if tab.usesVirtualWindowing {
                Divider().frame(height: 12)
                HStack(spacing: 4) {
                    Button {
                        store.setWindowIndex(tab.windowIndex - 1, for: tab)
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .disabled(tab.windowIndex <= 0)
                    .help("Previous 100,000 rows")

                    let fromRow = tab.windowStartRow + 1
                    let toRow = min(tab.totalRowCount, tab.windowStartRow + tab.windowRowCount)
                    Text("\(fromRow.formatted())–\(toRow.formatted())")
                        .font(MaclovingType.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)

                    Button {
                        store.setWindowIndex(tab.windowIndex + 1, for: tab)
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .disabled(tab.windowIndex >= tab.totalWindows - 1)
                    .help("Next 100,000 rows")
                }
            }

            // Cancellable live query or indexing progress
            if tab.isQuerying {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(tab.queryProgress?.statusMessage ?? "Querying…")
                        .font(MaclovingType.subheadline)
                        .foregroundStyle(.secondary)
                    Button("Cancel") {
                        store.cancelActiveQuery(for: tab)
                    }
                    .buttonStyle(.borderless)
                    .font(MaclovingType.subheadlineSemibold)
                }
            } else if !source.indexingProgress.isComplete && !source.indexingProgress.wasCancelled {
                HStack(spacing: 6) {
                    ProgressView(value: source.indexingProgress.fractionCompleted)
                        .progressViewStyle(.linear)
                        .frame(width: 68)
                    Text("Indexing \(Int(source.indexingProgress.fractionCompleted * 100))%")
                        .font(MaclovingType.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 8)

            if tab.pendingCSVEdits > 0 {
                HStack(spacing: 6) {
                    Text("\(tab.pendingCSVEdits) unsaved")
                        .font(MaclovingType.subheadlineSemibold)
                        .foregroundStyle(MaclovingColors.statusOrange)
                    Button("Revert") {
                        Task { await store.revertPendingCSVEdits(for: tab) }
                    }
                    .buttonStyle(.borderless)
                    .font(MaclovingType.subheadlineSemibold)
                    Button("Save") {
                        Task { await store.savePendingCSVEdits(for: tab) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                }
            }

            if let opts = tab.csvOptions {
                Button {
                    store.isShowingCSVOptions = true
                } label: {
                    Text("\(opts.encoding.rawValue) · \(opts.shortDelimiterBadge)")
                        .font(MaclovingType.subheadline)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Configure CSV encoding, delimiter, and header row")
            }

            Text(ByteCountFormatter.string(fromByteCount: Int64(source.fileSize), countStyle: .file))
                .font(MaclovingType.subheadline)
                .monospacedDigit()
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .frame(height: Metrics.tableStatusBarHeight)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Empty / Loading / Error States

    private var loadingState: some View {
        VStack(spacing: 10) {
            ProgressView(value: source.indexingProgress.fractionCompleted)
                .frame(width: 180)
            Text(source.indexingProgress.statusMessage.isEmpty ? "Loading table…" : source.indexingProgress.statusMessage)
                .font(MaclovingType.body)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyTableState: some View {
        VStack(spacing: 10) {
            Image(systemName: "tablecells")
                .font(.system(size: 28))
                .foregroundStyle(.tertiary)
            Text("No Rows to Display")
                .font(MaclovingType.title3)
            Text(tab.queryState.isFiltered
                 ? "No rows match your current search or filter conditions."
                 : "This table currently contains zero rows.")
                .font(MaclovingType.body)
                .foregroundStyle(.secondary)
            if tab.queryState.isFiltered {
                Button("Clear Filters") {
                    tab.queryState.searchText = ""
                    tab.queryState.filters.removeAll()
                    store.applyCurrentQuery(for: tab)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private func errorState(_ message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 26))
                .foregroundStyle(MaclovingColors.statusOrange)
            Text("Unable to Load Table")
                .font(MaclovingType.title3)
            Text(message)
                .font(MaclovingType.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            Button("Retry") {
                Task { await store.loadTableMetadataAndFirstPage(tab: tab, source: source) }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}

// MARK: - Multi-Condition Visual Filter Bar

struct FilterBarView: View {
    @Bindable var tab: WorkspaceTab
    @Bindable var store: WorkspaceStore

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if tab.queryState.filters.isEmpty {
                HStack(spacing: 8) {
                    Text("No active filters.")
                        .font(MaclovingType.subheadline)
                        .foregroundStyle(.secondary)
                    Button("Add Condition") {
                        store.addFilter(for: tab)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Spacer()
                }
            } else {
                ForEach($tab.queryState.filters) { $filter in
                    HStack(spacing: 8) {
                        Toggle("", isOn: $filter.isEnabled)
                            .toggleStyle(.checkbox)
                            .labelsHidden()
                            .onChange(of: filter.isEnabled) { _, _ in
                                store.applyCurrentQuery(for: tab)
                            }

                        Picker("Column", selection: $filter.columnIndex) {
                            ForEach(tab.columns) { col in
                                Text(col.name).tag(col.index)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 150)
                        .onChange(of: filter.columnIndex) { _, newIdx in
                            if newIdx < tab.columns.count {
                                filter.columnName = tab.columns[newIdx].name
                            }
                            store.applyCurrentQuery(for: tab)
                        }

                        Picker("Operator", selection: $filter.op) {
                            ForEach(FilterOperator.allCases) { op in
                                Text(op.rawValue).tag(op)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 140)
                        .onChange(of: filter.op) { _, _ in
                            store.applyCurrentQuery(for: tab)
                        }

                        if filter.op.requiresValue {
                            TextField("Value", text: $filter.value)
                                .textFieldStyle(.roundedBorder)
                                .font(MaclovingType.body)
                                .frame(minWidth: 120, maxWidth: 220)
                                .onSubmit {
                                    store.applyCurrentQuery(for: tab)
                                }
                        }

                        Button {
                            tab.queryState.filters.removeAll { $0.id == filter.id }
                            store.applyCurrentQuery(for: tab)
                        } label: {
                            Image(systemName: "minus.circle")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Remove condition")
                        .accessibilityLabel("Remove filter condition")
                    }
                }

                HStack(spacing: 8) {
                    Button {
                        store.addFilter(for: tab)
                    } label: {
                        Label("Add Condition", systemImage: "plus")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("Apply") {
                        store.applyCurrentQuery(for: tab)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button("Clear All") {
                        tab.queryState.filters.removeAll()
                        store.applyCurrentQuery(for: tab)
                    }
                    .buttonStyle(.borderless)
                    .font(MaclovingType.subheadline)

                    Spacer()
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(MaclovingColors.hoverFill.opacity(0.25))
    }
}
