import AppKit
import MegaDBEngine
import SwiftUI

/// Fixed 228 pt always-visible Macloving compact sidebar drawn directly on the translucent window material.
struct SidebarView: View {
    @Bindable var store: WorkspaceStore
    @State private var sidebarFilter: String = ""
    @State private var hoveredSourceID: UUID?
    @State private var isOpenFileHovered = false
    @Environment(\.colorScheme) private var colorScheme

    private var totalTableCount: Int {
        store.sources.reduce(0) { $0 + $1.tables.count }
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 2) {
                if totalTableCount > 10 {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        TextField("Filter tables", text: $sidebarFilter)
                            .font(MaclovingType.subheadline)
                            .textFieldStyle(.plain)
                        if !sidebarFilter.isEmpty {
                            Button { sidebarFilter = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background(MaclovingColors.hoverFill.opacity(0.45), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .padding(.bottom, 6)
                }

                if store.sources.isEmpty {
                    emptySidebarHint
                } else {
                    SidebarSectionHeader(title: "Sources", count: store.sources.count)
                    ForEach(store.sources) { source in
                        sourceGroup(source)
                    }
                }

                if !store.savedQueries.isEmpty {
                    SidebarSectionHeader(title: "Saved Queries", count: store.savedQueries.count)
                    ForEach(store.savedQueries) { query in
                        CompactSidebarRow(
                            symbol: "terminal",
                            title: query.title,
                            isSelected: false
                        ) {
                            if let tab = store.activeTab {
                                tab.sqlText = query.sql
                                tab.viewMode = .sql
                            }
                        }
                        .contextMenu {
                            Button("Load into SQL Editor") {
                                if let tab = store.activeTab {
                                    tab.sqlText = query.sql
                                    tab.viewMode = .sql
                                }
                            }
                            Divider()
                            Button("Delete Query", role: .destructive) {
                                store.deleteSavedQuery(query)
                            }
                        }
                    }
                }

                if !store.recentFileURLs.isEmpty {
                    SidebarSectionHeader(title: "Recent Files")
                    ForEach(store.recentFileURLs.prefix(5), id: \.self) { url in
                        CompactSidebarRow(
                            symbol: DataSourceFormat.detect(url: url).symbolName,
                            title: url.lastPathComponent,
                            isSelected: false
                        ) {
                            Task { await store.openFile(url: url) }
                        }
                        .help(url.path)
                    }
                }
            }
            .padding(.top, Metrics.trafficLightsInset)
            .padding(.horizontal, Metrics.sidebarHorizontalInset)
            .padding(.bottom, 12)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            sidebarFooter
        }
        .frame(width: Metrics.sidebarWidth)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("megadb.sidebar")
    }

    @ViewBuilder
    private func sourceGroup(_ source: OpenedSource) -> some View {
        let isSingleTableFile = source.tables.count == 1 && source.tables.first?.kind == .file
        let activeTab = store.activeTab

        if isSingleTableFile, let single = source.tables.first {
            let selected = activeTab?.sourceID == source.id && activeTab?.table.id == single.id
            CompactSidebarRow(
                symbol: source.format.symbolName,
                title: source.displayName,
                indentLevel: 0,
                isSelected: selected
            ) {
                Text(ByteCountFormatter.string(fromByteCount: Int64(source.fileSize), countStyle: .file))
                    .font(MaclovingType.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            } action: {
                Task { await store.selectTable(source: source, table: single) }
            }
            .help(source.url.path)
            .contextMenu { sourceContextMenu(source) }
        } else {
            // Multi-table source header (SQLite, DuckDB, SQL Dump, Excel)
            HStack(spacing: Metrics.sidebarIconLabelGap) {
                Button {
                    withAnimation(.snappy(duration: 0.16)) {
                        source.isExpanded.toggle()
                    }
                } label: {
                    Image(systemName: source.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 12, height: 12)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(source.isExpanded ? "Collapse \(source.displayName)" : "Expand \(source.displayName)")

                Image(systemName: source.format.symbolName)
                    .font(.system(size: Metrics.sidebarIconSize, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: Metrics.sidebarIconColumnWidth)
                    .accessibilityHidden(true)

                Text(source.displayName)
                    .font(MaclovingType.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 4)
                if hoveredSourceID == source.id {
                    Button {
                        store.requestCloseSource(source)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help("Close \(source.displayName)")
                    .accessibilityLabel("Close \(source.displayName)")
                }
            }
            .padding(.horizontal, 6)
            .frame(height: Metrics.sidebarRowHeight)
            .contentShape(Rectangle())
            .onHover { isOver in
                hoveredSourceID = isOver ? source.id : (hoveredSourceID == source.id ? nil : hoveredSourceID)
            }
            .onTapGesture {
                withAnimation(.snappy(duration: 0.16)) {
                    source.isExpanded.toggle()
                }
            }
            .help("\(source.displayName) (\(source.format.displayName)) — \(source.url.path)")
            .contextMenu { sourceContextMenu(source) }

            if source.isExpanded {
                if source.tables.isEmpty && !source.indexingProgress.isComplete {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text(source.indexingProgress.statusMessage)
                            .font(MaclovingType.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.leading, 32)
                    .padding(.vertical, 4)
                } else {
                    let filterQ = sidebarFilter.trimmingCharacters(in: .whitespacesAndNewlines)
                    let matchingTables = filterQ.isEmpty
                        ? source.tables
                        : source.tables.filter { $0.displayName.localizedCaseInsensitiveContains(filterQ) }
                    ForEach(matchingTables) { table in
                        let selected = activeTab?.sourceID == source.id && activeTab?.table.id == table.id
                        CompactSidebarRow(
                            symbol: table.kind.symbolName,
                            title: table.displayName,
                            indentLevel: 1,
                            isSelected: selected
                        ) {
                            if let est = table.estimatedRowCount {
                                Text(est.formatted())
                                    .font(MaclovingType.subheadline)
                                    .monospacedDigit()
                                    .foregroundStyle(.tertiary)
                            }
                        } action: {
                            Task { await store.selectTable(source: source, table: table) }
                        }
                        .contextMenu {
                            Button("Open in New Tab") {
                                Task { await store.selectTable(source: source, table: table, openInNewTab: true) }
                            }
                            if source.capabilities.supportsSQLConsole {
                                Button("Query in SQL Console") {
                                    Task {
                                        await store.selectTable(source: source, table: table)
                                        store.activeTab?.viewMode = .sql
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func sourceContextMenu(_ source: OpenedSource) -> some View {
        Button("Reveal in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([source.url])
        }
        Button("Copy File Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(source.url.path, forType: .string)
        }
        Divider()
        Button("Close Source", role: .destructive) {
            store.requestCloseSource(source)
        }
    }

    private var emptySidebarHint: some View {
        VStack(alignment: .leading, spacing: 6) {
            SidebarSectionHeader(title: "Workspace")
            Text("Open a CSV, SQLite, DuckDB, Parquet, SQL dump, JSON, or Excel file to inspect it.")
                .font(MaclovingType.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)
                .padding(.top, 2)
        }
    }

    private var sidebarFooter: some View {
        VStack(spacing: 8) {
            if let indexing = store.sources.first(where: { !$0.indexingProgress.isComplete && !$0.indexingProgress.wasCancelled }) {
                HStack(spacing: 8) {
                    ProgressView(value: indexing.indexingProgress.fractionCompleted)
                        .progressViewStyle(.linear)
                        .frame(maxWidth: .infinity)
                    Text("\(Int(indexing.indexingProgress.fractionCompleted * 100))%")
                        .font(MaclovingType.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Button {
                        indexing.cancelIndexing()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Cancel background indexing")
                    .accessibilityLabel("Cancel background indexing")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            Button {
                store.presentOpenPanel()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Open File…")
                        .font(MaclovingType.bodyMedium)
                }
                .foregroundStyle(MaclovingColors.primaryText)
                .frame(maxWidth: .infinity)
                .frame(height: 32)
                .background(
                    Color(nsColor: .quaternaryLabelColor).opacity(
                        isOpenFileHovered
                            ? (colorScheme == .dark ? 0.55 : 0.42)
                            : (colorScheme == .dark ? 0.35 : 0.25)
                    ),
                    in: Capsule()
                )
                .overlay(
                    Capsule().stroke(MaclovingColors.hairline.opacity(colorScheme == .dark ? 0.35 : 0.50), lineWidth: 0.75)
                )
            }
            .buttonStyle(.plain)
            .onHover { isOpenFileHovered = $0 }
            .glassEffect(.regular.interactive(), in: .capsule)
            .help("Open a database or data file (⌘O)")
            .accessibilityLabel("Open File")
        }
        .padding(.horizontal, Metrics.sidebarHorizontalInset)
        .padding(.top, 8)
        .padding(.bottom, Metrics.containerMargin)
    }
}
