import AppKit
import MegaDBEngine
import SwiftUI

/// Required Macloving inset rounded flat inspector panel (Section 6).
/// Reserved in parent layout with a 12 pt gutter; never overlaid on top of table columns.
struct InspectorPanelView: View {
    @Bindable var store: WorkspaceStore
    let tab: WorkspaceTab?
    let source: OpenedSource?
    var width: CGFloat = Metrics.inspectorWidth

    @State private var prettyPrintJSON = true
    @State private var rowSearchText = ""
    @State private var draftCellText = ""
    /// The row being edited, which a sort or filter can move while the draft is open.
    @State private var draftRow: MegaDBEngine.TableRow?
    @State private var isEditingCellDraft = false

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let panelShape = RoundedRectangle(cornerRadius: Metrics.inspectorRadius, style: .continuous)
        VStack(spacing: 0) {
            // Stationary capsule tab strip (32 pt track, 3 pt inset, 26 pt capsule selection)
            CapsuleSegmentedControl(
                options: InspectorTab.allCases,
                selection: $store.activeInspectorTab,
                trackHeight: Metrics.inspectorTabTrackHeight,
                inset: Metrics.inspectorTabInset,
                useGlassTrack: false
            ) { item in
                (symbol: item.symbol, title: nil, help: item.rawValue)
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 10)
            .onChange(of: store.activeInspectorTab) { _, newTab in
                if newTab == .stats, let tab, let colIdx = tab.selectedColumnIndex ?? (tab.columns.isEmpty ? nil : 0) {
                    Task { await store.loadColumnStats(columnIndex: colIdx, for: tab) }
                }
            }

            Divider()
                .opacity(0.6)

            // Independently scrollable inspector body
            Group {
                if let tab, let source {
                    switch store.activeInspectorTab {
                    case .cell:
                        cellBody(tab: tab, source: source)
                    case .row:
                        rowBody(tab: tab)
                    case .schema:
                        schemaBody(tab: tab, source: source)
                    case .stats:
                        statsBody(tab: tab)
                    }
                } else {
                    centeredEmptyState(
                        symbol: "sidebar.right",
                        title: "No Data Open",
                        message: "Open a file to inspect cells, rows, schemas, and column summaries."
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: width)
        .frame(maxHeight: .infinity)
        .background(
            colorScheme == .dark
                ? Color.white.opacity(0.055)
                : Color.black.opacity(0.035),
            in: panelShape
        )
        .clipShape(panelShape)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("megadb.inspector")
    }

    // MARK: - Cell Inspector

    @ViewBuilder
    private func cellBody(tab: WorkspaceTab, source: OpenedSource) -> some View {
        if let rowIndex = tab.selectedRowIndex,
           let rowData = tab.selectedRowData ?? tab.cachedRow(at: rowIndex),
           let colIdx = tab.selectedColumnIndex,
           colIdx < tab.columns.count {
            let column = tab.columns[colIdx]
            let cell = colIdx < rowData.values.count ? rowData.values[colIdx] : .null
            let prettyJSON = cell.prettyFormattedJSON()
            let displayString = (prettyPrintJSON ? prettyJSON : nil) ?? cell.displayText

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(column.name)
                                .font(MaclovingType.headline)
                                .lineLimit(2)
                            Text("Row \((rowIndex + 1).formatted()) · \(cell.typeLabel)")
                                .font(MaclovingType.subheadline)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 6)
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(cell.rawStringValue, forType: .string)
                            store.showToast("Copied cell")
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Copy cell value")
                        .accessibilityLabel("Copy cell value")
                    }

                    if prettyJSON != nil {
                        Toggle("Format JSON", isOn: $prettyPrintJSON)
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                            .font(MaclovingType.subheadline)
                    }

                    if source.capabilities.supportsInlineEdit && isEditingCellDraft {
                        TextEditor(text: $draftCellText)
                            .font(MaclovingType.monoBody)
                            .frame(minHeight: 150)
                            .padding(6)
                            .background(MaclovingColors.containerFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(MaclovingColors.hairline, lineWidth: 1)
                            )

                        HStack(spacing: 8) {
                            Button("Cancel") {
                                isEditingCellDraft = false
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button("Save Cell") {
                                let text = draftCellText
                                isEditingCellDraft = false
                                Task {
                                    await store.commitCellEdit(rowIndex: rowIndex, columnIndex: colIdx, newText: text, for: tab, row: draftRow)
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    } else {
                        Text(displayString)
                            .font(prettyJSON != nil ? MaclovingType.monoBody : MaclovingType.body)
                            .foregroundStyle(cell.isNull ? .tertiary : .primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(MaclovingColors.containerFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                        if source.capabilities.supportsInlineEdit {
                            Button("Edit Value…") {
                                draftCellText = cell.rawStringValue
                                draftRow = rowData
                                isEditingCellDraft = true
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }

                    Divider().opacity(0.6)

                    inspectorKeyValueRow(label: "Length", value: "\(cell.rawStringValue.count.formatted()) chars")
                    inspectorKeyValueRow(label: "Size", value: ByteCountFormatter.string(fromByteCount: Int64(cell.byteLength), countStyle: .file))
                    inspectorKeyValueRow(label: "Column Type", value: column.effectiveTypeLabel)
                }
                .padding(14)
            }
            .onChange(of: rowIndex) { _, _ in isEditingCellDraft = false }
            .onChange(of: colIdx) { _, _ in isEditingCellDraft = false }
        } else {
            centeredEmptyState(
                symbol: "text.viewfinder",
                title: "No Cell Selected",
                message: "Select a row in the table to inspect full cell text, formatted JSON, and metadata."
            )
        }
    }

    // MARK: - Row Inspector

    @ViewBuilder
    private func rowBody(tab: WorkspaceTab) -> some View {
        if let rowIndex = tab.selectedRowIndex,
           let rowData = tab.selectedRowData ?? tab.cachedRow(at: rowIndex) {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("Row \((rowIndex + 1).formatted())")
                        .font(MaclovingType.headline)
                        .monospacedDigit()
                    Spacer()
                    TextField("Filter fields", text: $rowSearchText)
                        .textFieldStyle(.roundedBorder)
                        .font(MaclovingType.subheadline)
                        .frame(width: 140)
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 8)

                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(tab.columns) { col in
                            let val = col.index < rowData.values.count ? rowData.values[col.index] : .null
                            if rowSearchText.isEmpty ||
                                col.name.localizedCaseInsensitiveContains(rowSearchText) ||
                                val.rawStringValue.localizedCaseInsensitiveContains(rowSearchText) {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text(col.name)
                                            .font(MaclovingType.subheadlineSemibold)
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                        Text(col.effectiveTypeLabel)
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(.tertiary)
                                    }
                                    Text(val.isNull ? "NULL" : val.displayText)
                                        .font(MaclovingType.body)
                                        .foregroundStyle(val.isNull ? .tertiary : .primary)
                                        .textSelection(.enabled)
                                        .lineLimit(4)
                                }
                                .padding(9)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(MaclovingColors.containerFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .onTapGesture {
                                    tab.selectedColumnIndex = col.index
                                    store.activeInspectorTab = .cell
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 14)
                }
            }
        } else {
            centeredEmptyState(
                symbol: "list.bullet.rectangle",
                title: "No Row Selected",
                message: "Select any row in the table to view all of its columns vertically."
            )
        }
    }

    // MARK: - Schema Inspector

    private func schemaBody(tab: WorkspaceTab, source: OpenedSource) -> some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(tab.table.displayName)
                        .font(MaclovingType.headline)
                    Text("\(source.format.displayName) · \(tab.columns.count.formatted()) columns · \(tab.totalRowCount.formatted()) rows")
                        .font(MaclovingType.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                VStack(spacing: 4) {
                    ForEach(tab.columns) { col in
                        let isHidden = tab.hiddenColumnIndices.contains(col.index)
                        HStack(spacing: 8) {
                            Button {
                                if isHidden {
                                    tab.hiddenColumnIndices.remove(col.index)
                                } else if tab.columns.count - tab.hiddenColumnIndices.count > 1 {
                                    tab.hiddenColumnIndices.insert(col.index)
                                }
                            } label: {
                                Image(systemName: isHidden ? "eye.slash" : "eye")
                                    .font(.system(size: 11))
                                    .foregroundStyle(isHidden ? .tertiary : .secondary)
                                    .frame(width: 16)
                            }
                            .buttonStyle(.plain)
                            .help(isHidden ? "Show column" : "Hide column")

                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 4) {
                                    Text(col.name)
                                        .font(MaclovingType.body)
                                        .foregroundStyle(isHidden ? .tertiary : .primary)
                                        .lineLimit(1)
                                    if col.isPrimaryKey {
                                        Text("PK")
                                            .font(.system(size: 9, weight: .semibold))
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(MaclovingColors.accent.opacity(0.16), in: Capsule())
                                            .foregroundStyle(MaclovingColors.accent)
                                    }
                                }
                            }
                            Spacer(minLength: 4)
                            Text(col.effectiveTypeLabel)
                                .font(MaclovingType.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(MaclovingColors.containerFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }

                if let ddl = tab.tableDDL, !ddl.isEmpty {
                    Divider().opacity(0.6)
                    Text("Table Definition (DDL)")
                        .font(MaclovingType.subheadlineSemibold)
                        .foregroundStyle(.secondary)
                    Text(ddl)
                        .font(MaclovingType.monoBody)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(MaclovingColors.containerFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            .padding(14)
        }
    }

    // MARK: - Column Statistics Inspector

    @ViewBuilder
    private func statsBody(tab: WorkspaceTab) -> some View {
        let selectedIdx = min(max(0, tab.selectedColumnIndex ?? 0), max(0, tab.columns.count - 1))
        if tab.columns.isEmpty {
            centeredEmptyState(symbol: "chart.bar", title: "No Columns", message: "Open a table with columns to compute statistics.")
        } else {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        Picker("Column", selection: Binding(
                            get: { selectedIdx },
                            set: { newIdx in
                                tab.selectedColumnIndex = newIdx
                                Task { await store.loadColumnStats(columnIndex: newIdx, for: tab) }
                            }
                        )) {
                            ForEach(tab.columns) { col in
                                Text(col.name).tag(col.index)
                            }
                        }
                        .labelsHidden()

                        Button {
                            Task { await store.loadColumnStats(columnIndex: selectedIdx, for: tab, force: true) }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Recompute statistics")
                    }

                    if tab.isLoadingStats {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Computing summary…")
                                .font(MaclovingType.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 12)
                    } else if let stats = tab.columnStatistics[selectedIdx] {
                        VStack(spacing: 6) {
                            inspectorKeyValueRow(label: stats.isExact ? "Total Rows" : "Sampled Rows", value: stats.sampleSize.formatted())
                            inspectorKeyValueRow(label: "Non-Null", value: stats.nonNullCount.formatted())
                            inspectorKeyValueRow(label: "Null / Empty", value: "\(stats.nullCount.formatted()) (\(String(format: "%.1f%%", stats.nullPercentage)))")
                            inspectorKeyValueRow(label: "Distinct", value: stats.distinctCount.formatted())
                            if let minVal = stats.minValue {
                                inspectorKeyValueRow(label: "Min", value: minVal)
                            }
                            if let maxVal = stats.maxValue {
                                inspectorKeyValueRow(label: "Max", value: maxVal)
                            }
                            if let avg = stats.averageNumeric {
                                inspectorKeyValueRow(label: "Average", value: String(format: "%.3f", avg))
                            }
                        }
                        .padding(10)
                        .background(MaclovingColors.containerFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                        if !stats.isExact {
                            HStack(spacing: 8) {
                                Text("Sampled for speed")
                                    .font(MaclovingType.subheadline)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("Compute Exact") {
                                    Task { await store.loadColumnStats(columnIndex: selectedIdx, for: tab, force: true, exact: true) }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }

                        if !stats.topValues.isEmpty {
                            Text("Top Values")
                                .font(MaclovingType.subheadlineSemibold)
                                .foregroundStyle(.secondary)

                            let maxCount = max(1, stats.topValues.first?.count ?? 1)
                            VStack(spacing: 6) {
                                ForEach(stats.topValues) { item in
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack {
                                            Text(item.value)
                                                .font(MaclovingType.subheadline)
                                                .lineLimit(1)
                                            Spacer()
                                            Text(item.count.formatted())
                                                .font(MaclovingType.subheadline)
                                                .monospacedDigit()
                                                .foregroundStyle(.secondary)
                                        }
                                        GeometryReader { geo in
                                            let w = geo.size.width * CGFloat(item.count) / CGFloat(maxCount)
                                            Capsule()
                                                .fill(MaclovingColors.accent.opacity(0.65))
                                                .frame(width: max(4, w), height: 4)
                                        }
                                        .frame(height: 4)
                                    }
                                }
                            }
                            .padding(10)
                            .background(MaclovingColors.containerFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    } else {
                        Button("Compute Statistics") {
                            Task { await store.loadColumnStats(columnIndex: selectedIdx, for: tab, force: true) }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                .padding(14)
            }
        }
    }

    // MARK: - Shared Helpers

    private func inspectorKeyValueRow(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(MaclovingType.subheadline)
                .foregroundStyle(.secondary)
            Spacer(minLength: 6)
            Text(value)
                .font(MaclovingType.subheadlineSemibold)
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func centeredEmptyState(symbol: String, title: String, message: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 24))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(MaclovingType.headline)
            Text(message)
                .font(MaclovingType.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 220)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
