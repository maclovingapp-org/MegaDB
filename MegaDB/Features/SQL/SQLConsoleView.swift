import AppKit
import MegaDBEngine
import SwiftUI

/// Analytical SQL editor and results grid backed by DuckDB or SQLite depending on the active source.
struct SQLConsoleView: View {
    @Bindable var tab: WorkspaceTab
    @Bindable var store: WorkspaceStore
    let source: OpenedSource

    @State private var isShowingSavePrompt = false
    @State private var queryTitleDraft = ""

    var body: some View {
        VStack(spacing: 0) {
            // Editor header & quick actions
            HStack(spacing: 10) {
                Text(engineLabel)
                    .font(MaclovingType.subheadlineSemibold)
                    .foregroundStyle(.secondary)

                Spacer()

                Button {
                    queryTitleDraft = "\(tab.table.name) query"
                    isShowingSavePrompt = true
                } label: {
                    Label("Save Query…", systemImage: "bookmark")
                        .font(MaclovingType.subheadline)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(tab.sqlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if tab.isRunningSQL {
                    Button("Cancel") {
                        store.cancelSQL(for: tab)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button {
                    Task { await store.runSQL(for: tab) }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 10))
                        Text(tab.isRunningSQL ? "Running…" : "Run (⌘↩)")
                    }
                    .font(MaclovingType.subheadlineSemibold)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .keyboardShortcut(.return, modifiers: [.command])
                .disabled(tab.isRunningSQL)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(MaclovingColors.hoverFill.opacity(0.22))

            // Monospaced SQL input editor
            TextEditor(text: $tab.sqlText)
                .font(.system(size: 13, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(10)
                .frame(minHeight: 130, idealHeight: 170, maxHeight: 260)
                .background(MaclovingColors.containerFill)

            Divider()

            // Result region
            if let error = tab.sqlError {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Query Error", systemImage: "exclamationmark.triangle.fill")
                        .font(MaclovingType.headline)
                        .foregroundStyle(MaclovingColors.statusRed)
                    Text(error)
                        .font(MaclovingType.monoBody)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else if tab.isRunningSQL {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Executing query…")
                        .font(MaclovingType.body)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let result = tab.sqlResult {
                sqlResultSection(result)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "terminal")
                        .font(.system(size: 26))
                        .foregroundStyle(.tertiary)
                    Text("SQL Query Console")
                        .font(MaclovingType.title3)
                    Text("Write a SQL query above and press ⌘↩ to run it against \(source.displayName).")
                        .font(MaclovingType.body)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(24)
            }
        }
        .popover(isPresented: $isShowingSavePrompt) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Save SQL Query")
                    .font(MaclovingType.headline)
                TextField("Query name", text: $queryTitleDraft)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)
                    .onSubmit {
                        store.saveQuery(title: queryTitleDraft, sql: tab.sqlText)
                        isShowingSavePrompt = false
                    }
                HStack {
                    Spacer()
                    Button("Cancel") { isShowingSavePrompt = false }
                    Button("Save") {
                        store.saveQuery(title: queryTitleDraft, sql: tab.sqlText)
                        isShowingSavePrompt = false
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(14)
        }
    }

    private var engineLabel: String {
        switch source.format {
        case .sqlite, .sqlDump:
            return "SQLite Engine · Querying \(source.displayName)"
        case .duckdb, .parquet:
            return "DuckDB Engine · Querying \(source.displayName)"
        case .csv, .tsv, .json, .jsonl:
            return "DuckDB Analytical SQL · Registered table: data"
        case .xlsx:
            return "SQL Console"
        }
    }

    @ViewBuilder
    private func sqlResultSection(_ result: SQLQueryResult) -> some View {
        VStack(spacing: 0) {
            if let msg = result.message, result.columns.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(MaclovingColors.statusGreen)
                    Text(msg)
                        .font(MaclovingType.body)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                SQLResultGridView(result: result)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()
            HStack(spacing: 12) {
                Text("\(result.rows.count.formatted()) rows shown")
                    .font(MaclovingType.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                if result.totalRowCount > result.rows.count {
                    Text("(\(result.totalRowCount.formatted()) total)")
                        .font(MaclovingType.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
                Text("·")
                    .font(MaclovingType.subheadline)
                    .foregroundStyle(.tertiary)
                Text(String(format: "%.1f ms", result.elapsedSeconds * 1000))
                    .font(MaclovingType.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 14)
            .frame(height: Metrics.tableStatusBarHeight)
        }
    }
}

/// Fast read-only AppKit NSTableView for displaying SQL query results.
struct SQLResultGridView: NSViewRepresentable {
    let result: SQLQueryResult

    func makeCoordinator() -> Coordinator { Coordinator(result: result) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.backgroundColor = .controlBackgroundColor

        let table = NSTableView()
        table.style = .plain
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.rowHeight = 24
        table.backgroundColor = .controlBackgroundColor
        table.headerView = NSTableHeaderView()
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        scroll.documentView = table
        context.coordinator.sync(table: table, result: result)
        return scroll
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let table = scrollView.documentView as? NSTableView else { return }
        context.coordinator.sync(table: table, result: result)
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var result: SQLQueryResult
        private var columnSignature: [String] = []

        init(result: SQLQueryResult) {
            self.result = result
        }

        func sync(table: NSTableView, result: SQLQueryResult) {
            self.result = result
            let sig = result.columns.map { "\($0.index):\($0.name)" }
            if sig != columnSignature {
                columnSignature = sig
                for col in table.tableColumns { table.removeTableColumn(col) }
                for desc in result.columns {
                    let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("sql_\(desc.index)"))
                    col.title = desc.name
                    col.minWidth = 80
                    col.width = min(max(CGFloat(desc.name.count) * 8.5 + 32, 120), 260)
                    table.addTableColumn(col)
                }
            }
            table.reloadData()
        }

        func numberOfRows(in tableView: NSTableView) -> Int {
            result.rows.count
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, row < result.rows.count else { return nil }
            let id = NSUserInterfaceItemIdentifier("SQLResultCell")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? MegaCellView) ?? MegaCellView(isRowNumber: false)
            cell.identifier = id
            let idx = Int(tableColumn.identifier.rawValue.dropFirst(4)) ?? 0
            let val = idx < result.rows[row].values.count ? result.rows[row].values[idx] : .null
            cell.label.font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
            cell.label.stringValue = val.isNull ? "NULL" : val.tableCellPreview
            cell.label.textColor = val.isNull ? .tertiaryLabelColor : .labelColor
            return cell
        }
    }
}

/// Chunked Raw SQL viewer for `.sql` dump files (loads 256 KB slices on demand so multi-GB dumps stay responsive).
struct RawSQLViewerView: View {
    @Bindable var tab: WorkspaceTab
    @Bindable var store: WorkspaceStore
    let source: OpenedSource

    var body: some View {
        VStack(spacing: 0) {
            ScrollView([.vertical, .horizontal]) {
                Text(tab.rawSQLText.isEmpty ? "Loading SQL source…" : tab.rawSQLText)
                    .font(MaclovingType.monoBody)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            HStack(spacing: 12) {
                Text("Loaded \(ByteCountFormatter.string(fromByteCount: Int64(tab.rawSQLNextOffset), countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: Int64(source.fileSize), countStyle: .file))")
                    .font(MaclovingType.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer()
                if !tab.rawSQLIsEOF {
                    Button("Load Next 256 KB") {
                        Task { await store.loadNextRawSQLChunk(tab: tab, source: source) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: Metrics.tableStatusBarHeight)
        }
    }
}
