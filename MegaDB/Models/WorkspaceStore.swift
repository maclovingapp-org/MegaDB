import AppKit
import Foundation
import MegaDBEngine
import Observation
import SwiftUI

// MARK: - App Preferences

@Observable
@MainActor
final class AppSettingsStore {
    static let shared = AppSettingsStore()

    var defaultPageBatchSize: Int {
        didSet { UserDefaults.standard.set(defaultPageBatchSize, forKey: "megadb.pageBatchSize") }
    }
    var showRowNumbers: Bool {
        didSet { UserDefaults.standard.set(showRowNumbers, forKey: "megadb.showRowNumbers") }
    }
    var alternatingRowBackgrounds: Bool {
        didSet { UserDefaults.standard.set(alternatingRowBackgrounds, forKey: "megadb.alternatingRows") }
    }
    var monospaceCells: Bool {
        didSet { UserDefaults.standard.set(monospaceCells, forKey: "megadb.monospaceCells") }
    }
    var defaultTableFontSize: Double {
        didSet { UserDefaults.standard.set(defaultTableFontSize, forKey: "megadb.tableFontSize") }
    }
    var autoComputeStatsOnInspect: Bool {
        didSet { UserDefaults.standard.set(autoComputeStatsOnInspect, forKey: "megadb.autoStats") }
    }
    var confirmBeforeRowDelete: Bool {
        didSet { UserDefaults.standard.set(confirmBeforeRowDelete, forKey: "megadb.confirmDelete") }
    }
    var defaultCSVHasHeader: Bool {
        didSet { UserDefaults.standard.set(defaultCSVHasHeader, forKey: "megadb.csvHasHeader") }
    }
    var sqlResultRowLimit: Int {
        didSet { UserDefaults.standard.set(sqlResultRowLimit, forKey: "megadb.sqlRowLimit") }
    }
    var rememberRecentFiles: Bool {
        didSet { UserDefaults.standard.set(rememberRecentFiles, forKey: "megadb.rememberRecent") }
    }

    private init() {
        let d = UserDefaults.standard
        self.defaultPageBatchSize = d.object(forKey: "megadb.pageBatchSize") as? Int ?? 256
        self.showRowNumbers = d.object(forKey: "megadb.showRowNumbers") as? Bool ?? true
        self.alternatingRowBackgrounds = d.object(forKey: "megadb.alternatingRows") as? Bool ?? true
        self.monospaceCells = d.object(forKey: "megadb.monospaceCells") as? Bool ?? false
        self.defaultTableFontSize = d.object(forKey: "megadb.tableFontSize") as? Double ?? 12.5
        self.autoComputeStatsOnInspect = d.object(forKey: "megadb.autoStats") as? Bool ?? true
        self.confirmBeforeRowDelete = d.object(forKey: "megadb.confirmDelete") as? Bool ?? true
        self.defaultCSVHasHeader = d.object(forKey: "megadb.csvHasHeader") as? Bool ?? true
        self.sqlResultRowLimit = d.object(forKey: "megadb.sqlRowLimit") as? Int ?? 50_000
        self.rememberRecentFiles = d.object(forKey: "megadb.rememberRecent") as? Bool ?? true
    }

    func restoreDefaults() {
        defaultPageBatchSize = 256
        showRowNumbers = true
        alternatingRowBackgrounds = true
        monospaceCells = false
        defaultTableFontSize = 12.5
        autoComputeStatsOnInspect = true
        confirmBeforeRowDelete = true
        defaultCSVHasHeader = true
        sqlResultRowLimit = 50_000
        rememberRecentFiles = true
    }
}

// MARK: - Workspace Domain Models

enum WorkspaceViewMode: String, CaseIterable, Identifiable {
    case table = "Table"
    case sql = "SQL"
    case rawSQL = "Raw SQL"

    var id: String { rawValue }
}

enum InspectorTab: String, CaseIterable, Identifiable {
    case cell = "Cell"
    case row = "Row"
    case schema = "Schema"
    case stats = "Stats"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .cell: return "text.viewfinder"
        case .row: return "list.bullet.rectangle"
        case .schema: return "tablecells.badge.ellipsis"
        case .stats: return "chart.bar"
        }
    }
}

struct SavedSQLQuery: Identifiable, Hashable, Codable {
    let id: UUID
    var title: String
    var sql: String
    var createdAt: Date

    init(id: UUID = UUID(), title: String, sql: String, createdAt: Date = Date()) {
        self.id = id
        self.title = title
        self.sql = sql
        self.createdAt = createdAt
    }
}

@Observable
@MainActor
final class OpenedSource: Identifiable {
    let id: UUID
    let url: URL
    let format: DataSourceFormat
    let fileSize: UInt64
    let capabilities: DataSourceCapabilities
    let session: DataSourceSession
    let securityScopedAccess: Bool

    var tables: [TableReference] = []
    var isExpanded: Bool = true
    var indexingProgress: IndexingProgress
    /// CSV edits not yet saved to the file. Closing the source or quitting asks about them first.
    var unsavedEdits: Int = 0
    var indexTask: Task<Void, Never>?

    init(
        session: DataSourceSession,
        url: URL,
        format: DataSourceFormat,
        fileSize: UInt64,
        capabilities: DataSourceCapabilities,
        securityScopedAccess: Bool
    ) {
        self.id = UUID()
        self.session = session
        self.url = url
        self.format = format
        self.fileSize = fileSize
        self.capabilities = capabilities
        self.securityScopedAccess = securityScopedAccess
        self.indexingProgress = IndexingProgress(
            indexedBytes: 0,
            totalBytes: fileSize,
            indexedRows: 0,
            isComplete: format != .csv && format != .tsv && format != .jsonl && format != .sqlDump,
            statusMessage: "Opening…"
        )
    }

    var displayName: String { url.lastPathComponent }

    func cancelIndexing() {
        indexTask?.cancel()
        indexTask = nil
    }

    func cleanup() {
        cancelIndexing()
        if securityScopedAccess {
            url.stopAccessingSecurityScopedResource()
        }
    }
}

/// Manages one open table/SQL/RawSQL tab with 100K-row virtual windowing (keeping NSTableView silky at 120 Hz
/// even on 500M-row / 50 GB datasets) and cancellable bounded page prefetching.
@Observable
@MainActor
final class WorkspaceTab: Identifiable {
    let id: UUID
    let sourceID: UUID
    var table: TableReference
    var viewMode: WorkspaceViewMode = .table

    var columns: [ColumnDescriptor] = []
    var totalRowCount: Int = 0
    var isRowCountExact: Bool = true
    var tableDDL: String?
    var csvOptions: CSVParseOptions?
    var pendingCSVEdits: Int = 0

    /// Virtual windowing keeps NSTableView height <= 2.6M pt even on 500M-row / 50 GB files.
    static let virtualWindowSize: Int = 100_000
    var windowIndex: Int = 0

    var totalWindows: Int {
        max(1, (totalRowCount + Self.virtualWindowSize - 1) / Self.virtualWindowSize)
    }

    var windowStartRow: Int {
        windowIndex * Self.virtualWindowSize
    }

    var windowRowCount: Int {
        guard totalRowCount > windowStartRow else { return 0 }
        return min(Self.virtualWindowSize, totalRowCount - windowStartRow)
    }

    var usesVirtualWindowing: Bool {
        totalRowCount > Self.virtualWindowSize
    }

    var queryState: TableQueryState = TableQueryState()
    var isFilterBarVisible: Bool = false
    var isQuerying: Bool = false
    var queryProgress: IndexingProgress?
    var errorMessage: String?

    /// Paged row cache keyed by global page index (`globalRowIndex / pageSize`).
    static let pageSize: Int = 256
    private static let maxCachedPages: Int = 48
    var pageCache: [Int: [MegaDBEngine.TableRow]] = [:]
    private var pageLRU: [Int] = []
    var inFlightPageTasks: [Int: Task<Void, Never>] = [:]

    /// Separated revisions so page arrivals ONLY redraw affected rows (never full `reloadData()`).
    var structuralRevision: Int = 0
    var rowCountRevision: Int = 0
    var pageLoadRevision: Int = 0
    var lastLoadedGlobalRange: Range<Int>?

    /// Selection state (global row indices; drives Inspector and table highlight).
    var selectedRowIndexes: IndexSet = []
    var selectedRowIndex: Int?
    var selectedColumnIndex: Int?
    var selectedRowData: MegaDBEngine.TableRow?
    var selectionRevision: Int = 0

    /// Column visibility & stats
    var hiddenColumnIndices: Set<Int> = []
    var columnStatistics: [Int: ColumnStatistics] = [:]
    var isLoadingStats: Bool = false

    /// SQL Console state
    var sqlText: String = ""
    var sqlResult: SQLQueryResult?
    var sqlError: String?
    var isRunningSQL: Bool = false

    /// Raw SQL Source preview state (for `.sql` dump files)
    var rawSQLText: String = ""
    var rawSQLNextOffset: UInt64 = 0
    var rawSQLIsEOF: Bool = false

    /// Scroll request token for Go to Row (`⌘G`) — `row` is global 0-based row index.
    var scrollToRowRequest: (id: UUID, row: Int)?

    var activeQueryTask: Task<Void, Never>?
    var exactCountTask: Task<Void, Never>?
    var statsTask: Task<Void, Never>?
    var sqlTask: Task<Void, Never>?

    init(sourceID: UUID, table: TableReference) {
        self.id = UUID()
        self.sourceID = sourceID
        self.table = table
    }

    func cachedRow(at globalRowIndex: Int) -> MegaDBEngine.TableRow? {
        let page = globalRowIndex / Self.pageSize
        let offset = globalRowIndex % Self.pageSize
        guard let rows = pageCache[page], offset >= 0, offset < rows.count else { return nil }
        return rows[offset]
    }

    func storePage(_ page: Int, rows: [MegaDBEngine.TableRow]) {
        inFlightPageTasks.removeValue(forKey: page)
        pageCache[page] = rows
        pageLRU.removeAll { $0 == page }
        pageLRU.append(page)
        if pageLRU.count > Self.maxCachedPages {
            let evicted = pageLRU.removeFirst()
            pageCache.removeValue(forKey: evicted)
        }
        let start = page * Self.pageSize
        lastLoadedGlobalRange = start..<(start + rows.count)
        pageLoadRevision &+= 1
    }

    func finishPageLoadFailed(_ page: Int) {
        inFlightPageTasks.removeValue(forKey: page)
    }

    func cancelOutOfRangePageTasks(keeping pageRange: ClosedRange<Int>) {
        for (page, task) in inFlightPageTasks where !pageRange.contains(page) {
            task.cancel()
            inFlightPageTasks.removeValue(forKey: page)
        }
    }

    func cancelAllBackgroundWork() {
        activeQueryTask?.cancel()
        activeQueryTask = nil
        exactCountTask?.cancel()
        exactCountTask = nil
        statsTask?.cancel()
        statsTask = nil
        sqlTask?.cancel()
        sqlTask = nil
        for (_, task) in inFlightPageTasks { task.cancel() }
        inFlightPageTasks.removeAll()
    }

    func invalidatePages() {
        for (_, task) in inFlightPageTasks { task.cancel() }
        inFlightPageTasks.removeAll()
        pageCache.removeAll()
        pageLRU.removeAll()
        structuralRevision &+= 1
    }
}

// MARK: - Window Workspace Store

@Observable
@MainActor
final class WorkspaceStore {
    var sources: [OpenedSource] = []
    var tabs: [WorkspaceTab] = []
    var activeTabID: UUID?
    var savedQueries: [SavedSQLQuery] = []
    var recentFileURLs: [URL] = []

    var isInspectorVisible: Bool = true
    var inspectorWidth: CGFloat = Metrics.inspectorWidth
    var activeInspectorTab: InspectorTab = .cell
    var isShowingGoToRow: Bool = false
    var isShowingExportSheet: Bool = false
    var isShowingCSVOptions: Bool = false
    var bannerError: String?
    var toastMessage: String?

    let settings = AppSettingsStore.shared

    private static let recentFilesKey = "megadb.recentFilePaths"
    private static let savedQueriesKey = "megadb.savedQueries"

    /// Every window's store, so quitting can find unsaved edits.
    private static let openStores = NSHashTable<WorkspaceStore>.weakObjects()
    static var all: [WorkspaceStore] { openStores.allObjects }

    init() {
        loadPersistedMetadata()
        Self.openStores.add(self)
    }

    var sourcesWithUnsavedEdits: [OpenedSource] { sources.filter { $0.unsavedEdits > 0 } }

    private func refreshUnsavedEdits(tab: WorkspaceTab, source: OpenedSource) async {
        let count = await source.session.pendingCSVEditCount()
        source.unsavedEdits = count
        for other in tabs where other.sourceID == source.id { other.pendingCSVEdits = count }
        tab.pendingCSVEdits = count
    }

    /// Saves every source with edits. False when one couldn't be saved.
    func saveAllEdits() async -> Bool {
        var saved = true
        for source in sourcesWithUnsavedEdits {
            do {
                try await source.session.savePendingCSVEdits(to: nil)
                source.unsavedEdits = 0
            } catch {
                bannerError = error.localizedDescription
                saved = false
            }
        }
        return saved
    }

    /// Closes a source the user asked to close, after asking about unsaved edits.
    func requestCloseSource(_ source: OpenedSource) {
        guard source.unsavedEdits > 0 else { closeSource(source); return }
        switch UnsavedEditsAlert.run(files: [source.displayName]) {
        case .save:
            Task {
                do {
                    try await source.session.savePendingCSVEdits(to: nil)
                    closeSource(source)
                } catch {
                    bannerError = error.localizedDescription
                }
            }
        case .discard: closeSource(source)
        case .cancel: break
        }
    }

    /// Deletes a row the user asked to delete, after asking when Settings says so.
    func requestDeleteRow(at globalRowIndex: Int, for tab: WorkspaceTab) {
        guard let row = tab.cachedRow(at: globalRowIndex) else { return }
        if settings.confirmBeforeRowDelete {
            let alert = NSAlert()
            alert.messageText = "Delete row \((globalRowIndex + 1).formatted())?"
            alert.informativeText = "The row is removed from the database at once. You can’t undo this."
            alert.addButton(withTitle: "Delete").hasDestructiveAction = true
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        Task { await deleteRow(at: globalRowIndex, for: tab, row: row) }
    }

    var activeTab: WorkspaceTab? {
        guard let activeTabID else { return tabs.first }
        return tabs.first { $0.id == activeTabID }
    }

    var activeSource: OpenedSource? {
        guard let tab = activeTab else { return sources.first }
        return sources.first { $0.id == tab.sourceID }
    }

    func source(for id: UUID) -> OpenedSource? {
        sources.first { $0.id == id }
    }

    // MARK: - Open File

    func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.title = "Open Database or Data File"
        panel.prompt = "Open"
        panel.message = "Select CSV, TSV, SQLite, DuckDB, Parquet, SQL dump, JSON, JSONL, or Excel files."
        if panel.runModal() == .OK {
            for url in panel.urls {
                Task { await openFile(url: url) }
            }
        }
    }

    func openFile(url: URL) async {
        if let existing = sources.first(where: { $0.url.standardizedFileURL == url.standardizedFileURL }) {
            if let firstTable = existing.tables.first {
                await selectTable(source: existing, table: firstTable)
            }
            return
        }

        let gotScope = url.startAccessingSecurityScopedResource()
        do {
            let session = try await DataSourceSession(url: url)
            let opened = OpenedSource(
                session: session,
                url: url,
                format: await session.format,
                fileSize: await session.fileSize,
                capabilities: await session.capabilities,
                securityScopedAccess: gotScope
            )
            sources.append(opened)
            recordRecentFile(url)

            if opened.format == .sqlDump {
                let placeholderRef = TableReference(schema: nil, name: url.lastPathComponent, kind: .file)
                let tab = WorkspaceTab(sourceID: opened.id, table: placeholderRef)
                tab.viewMode = .rawSQL
                tabs.append(tab)
                activeTabID = tab.id
                await loadNextRawSQLChunk(tab: tab, source: opened)

                opened.indexTask = Task { [weak self, weak opened] in
                    guard let self, let opened else { return }
                    do {
                        try await opened.session.prepareIndex { progress in
                            Task { @MainActor in
                                opened.indexingProgress = progress
                            }
                        }
                        let tables = try await opened.session.listTables()
                        opened.tables = tables
                        if let first = tables.first {
                            tab.table = first
                            tab.viewMode = .table
                            await self.loadTableMetadataAndFirstPage(tab: tab, source: opened)
                        }
                    } catch {
                        if !Task.isCancelled { self.bannerError = error.localizedDescription }
                    }
                }
                return
            }

            let tables = try await session.listTables()
            opened.tables = tables

            if let first = tables.first {
                await selectTable(source: opened, table: first)
            }

            // Off-actor sparse indexing for CSV/TSV/JSONL — updates rowCountRevision smoothly (never triggers reloadData!)
            if opened.format == .csv || opened.format == .tsv || opened.format == .jsonl {
                opened.indexTask = Task { [weak self, weak opened] in
                    guard let self, let opened else { return }
                    do {
                        try await opened.session.prepareIndex { progress in
                            Task { @MainActor in
                                opened.indexingProgress = progress
                                for tab in self.tabs where tab.sourceID == opened.id && !tab.queryState.isFiltered && tab.queryState.sort == nil {
                                    if tab.totalRowCount != progress.indexedRows {
                                        tab.totalRowCount = progress.indexedRows
                                        tab.isRowCountExact = progress.isComplete
                                        tab.rowCountRevision &+= 1
                                    }
                                }
                            }
                        }
                        if let tab = self.tabs.first(where: { $0.sourceID == opened.id }) {
                            let finalCount = try await opened.session.rowCount(for: tab.table, columns: tab.columns, query: tab.queryState)
                            tab.totalRowCount = finalCount
                            tab.isRowCountExact = true
                            tab.rowCountRevision &+= 1
                        }
                    } catch {
                        if !Task.isCancelled { self.bannerError = error.localizedDescription }
                    }
                }
            }
        } catch {
            if gotScope { url.stopAccessingSecurityScopedResource() }
            bannerError = error.localizedDescription
        }
    }

    func closeSource(_ source: OpenedSource) {
        source.cleanup()
        for tab in tabs where tab.sourceID == source.id { tab.cancelAllBackgroundWork() }
        sources.removeAll { $0.id == source.id }
        tabs.removeAll { $0.sourceID == source.id }
        if activeTabID == nil || !tabs.contains(where: { $0.id == activeTabID }) {
            activeTabID = tabs.first?.id
        }
    }

    func closeTab(_ tab: WorkspaceTab) {
        tab.cancelAllBackgroundWork()
        tabs.removeAll { $0.id == tab.id }
        if activeTabID == tab.id {
            activeTabID = tabs.last?.id
        }
    }

    // MARK: - Table Selection & Instant Open

    func selectTable(source: OpenedSource, table: TableReference, openInNewTab: Bool = false) async {
        if !openInNewTab, let existing = tabs.first(where: { $0.sourceID == source.id && $0.table.id == table.id }) {
            activeTabID = existing.id
            return
        }
        let tab = WorkspaceTab(sourceID: source.id, table: table)
        tabs.append(tab)
        activeTabID = tab.id
        await loadTableMetadataAndFirstPage(tab: tab, source: source)
    }

    func loadTableMetadataAndFirstPage(tab: WorkspaceTab, source: OpenedSource) async {
        tab.cancelAllBackgroundWork()
        tab.errorMessage = nil
        tab.windowIndex = 0
        do {
            let cols = try await source.session.columns(for: tab.table)
            tab.columns = cols
            tab.tableDDL = try await source.session.tableDDL(for: tab.table)
            tab.csvOptions = await source.session.currentCSVOptions()
            tab.pendingCSVEdits = await source.session.pendingCSVEditCount()
            if tab.sqlText.isEmpty {
                tab.sqlText = await source.session.defaultSQLQuery(for: tab.table)
            }

            // Instant O(1)/O(log N) row estimate so first paint takes < 10 ms even on 50 GB databases!
            let est = try await source.session.fastEstimatedRowCount(for: tab.table, columns: cols, query: tab.queryState)
            tab.totalRowCount = est.count
            tab.isRowCountExact = est.isExact
            tab.invalidatePages()

            // Immediately load Page 0
            await prefetchPage(pageIndex: 0, for: tab, source: source)

            // If estimate wasn't exact (e.g. >50K-row SQLite table), compute exact COUNT(*) lazily off-actor!
            if !est.isExact && (source.format == .sqlite || source.format == .sqlDump) {
                let tableRef = tab.table
                let querySnapshot = tab.queryState
                tab.exactCountTask = Task { [weak tab, weak source] in
                    guard let tab, let source else { return }
                    if let exact = try? await source.session.rowCount(for: tableRef, columns: cols, query: querySnapshot),
                       !Task.isCancelled {
                        // Rows with gaps between their IDs were shown at estimated places until now.
                        if exact != tab.totalRowCount { tab.invalidatePages() }
                        tab.totalRowCount = exact
                        tab.isRowCountExact = true
                        tab.rowCountRevision &+= 1
                    }
                }
            }
        } catch {
            tab.errorMessage = error.localizedDescription
        }
    }

    // MARK: - Bounded Cancellable Page Prefetcher (Zero Task Storms)

    func updateVisibleRows(_ globalRowRange: Range<Int>, for tab: WorkspaceTab) {
        guard let source = source(for: tab.sourceID), !globalRowRange.isEmpty else { return }
        let startPage = max(0, globalRowRange.lowerBound / WorkspaceTab.pageSize)
        let endPage = max(startPage, (globalRowRange.upperBound - 1) / WorkspaceTab.pageSize)
        let keepRange = max(0, startPage - 1)...(endPage + 1)

        // Cancel stale fetches from regions the user already scrolled past!
        tab.cancelOutOfRangePageTasks(keeping: keepRange)

        // Prioritize currently visible pages first, then 1 page look-ahead
        for page in startPage...min(endPage + 1, max(0, (tab.totalRowCount - 1) / WorkspaceTab.pageSize)) {
            schedulePageFetch(pageIndex: page, for: tab, source: source)
        }
    }

    func requestPageIfNeeded(globalRowIndex: Int, for tab: WorkspaceTab) {
        guard let source = source(for: tab.sourceID), globalRowIndex >= 0 else { return }
        let page = globalRowIndex / WorkspaceTab.pageSize
        schedulePageFetch(pageIndex: page, for: tab, source: source)
    }

    private func schedulePageFetch(pageIndex: Int, for tab: WorkspaceTab, source: OpenedSource) {
        guard tab.pageCache[pageIndex] == nil, tab.inFlightPageTasks[pageIndex] == nil else { return }
        // Cap simultaneous in-flight page fetches to 3 so disk/DB never thrashes during rapid scrolling
        guard tab.inFlightPageTasks.count < 3 else { return }

        let task = Task { [weak self, weak tab, weak source] in
            guard let self, let tab, let source else { return }
            await self.loadPage(pageIndex: pageIndex, for: tab, source: source)
        }
        tab.inFlightPageTasks[pageIndex] = task
    }

    private func prefetchPage(pageIndex: Int, for tab: WorkspaceTab, source: OpenedSource) async {
        guard tab.pageCache[pageIndex] == nil else { return }
        await loadPage(pageIndex: pageIndex, for: tab, source: source)
    }

    private func loadPage(pageIndex: Int, for tab: WorkspaceTab, source: OpenedSource) async {
        let start = pageIndex * WorkspaceTab.pageSize
        let end = min(max(tab.totalRowCount, start + WorkspaceTab.pageSize), start + WorkspaceTab.pageSize)
        guard start < end else {
            tab.finishPageLoadFailed(pageIndex)
            return
        }
        do {
            try Task.checkCancellation()
            let rows = try await source.session.fetchRows(
                for: tab.table,
                columns: tab.columns,
                range: start..<end,
                query: tab.queryState
            )
            guard !Task.isCancelled else {
                tab.finishPageLoadFailed(pageIndex)
                return
            }
            tab.storePage(pageIndex, rows: rows)
            if let selRow = tab.selectedRowIndex, selRow >= start && selRow < start + rows.count {
                tab.selectedRowData = rows[selRow - start]
            }
        } catch {
            tab.finishPageLoadFailed(pageIndex)
        }
    }

    // MARK: - Virtual Window Navigation (for >100K-row / 50 GB tables)

    func setWindowIndex(_ newIndex: Int, for tab: WorkspaceTab) {
        let clamped = min(max(0, newIndex), max(0, tab.totalWindows - 1))
        guard clamped != tab.windowIndex else { return }
        tab.windowIndex = clamped
        tab.structuralRevision &+= 1
        let startRow = tab.windowStartRow
        if let source = source(for: tab.sourceID) {
            schedulePageFetch(pageIndex: startRow / WorkspaceTab.pageSize, for: tab, source: source)
        }
    }

    func jumpToGlobalRow(_ globalRow: Int, for tab: WorkspaceTab) {
        guard tab.totalRowCount > 0 else { return }
        let clamped = min(max(0, globalRow), tab.totalRowCount - 1)
        let targetWindow = clamped / WorkspaceTab.virtualWindowSize
        if tab.windowIndex != targetWindow {
            tab.windowIndex = targetWindow
            tab.structuralRevision &+= 1
        }
        tab.scrollToRowRequest = (UUID(), clamped)
        requestPageIfNeeded(globalRowIndex: clamped, for: tab)
    }

    // MARK: - Search, Sort & Filter (Cancellable)

    func cancelActiveQuery(for tab: WorkspaceTab) {
        tab.activeQueryTask?.cancel()
        tab.activeQueryTask = nil
        tab.isQuerying = false
        tab.queryProgress = nil
    }

    func applyCurrentQuery(for tab: WorkspaceTab) {
        guard let source = source(for: tab.sourceID) else { return }
        tab.activeQueryTask?.cancel()
        tab.exactCountTask?.cancel()
        let query = tab.queryState
        tab.isQuerying = true
        tab.errorMessage = nil
        tab.windowIndex = 0

        tab.activeQueryTask = Task { [weak tab, weak source] in
            guard let tab, let source else { return }
            do {
                let count = try await source.session.applyQuery(
                    table: tab.table,
                    columns: tab.columns,
                    query: query
                ) { progress in
                    Task { @MainActor in
                        tab.queryProgress = progress
                    }
                }
                guard !Task.isCancelled else { return }
                tab.totalRowCount = count
                tab.isRowCountExact = true
                tab.invalidatePages()
                tab.isQuerying = false
                tab.queryProgress = nil
                await self.prefetchPage(pageIndex: 0, for: tab, source: source)
            } catch {
                if !Task.isCancelled {
                    tab.errorMessage = error.localizedDescription
                    tab.isQuerying = false
                    tab.queryProgress = nil
                }
            }
        }
    }

    func toggleSort(columnIndex: Int, for tab: WorkspaceTab) {
        guard columnIndex >= 0, columnIndex < tab.columns.count else { return }
        let col = tab.columns[columnIndex]
        if let current = tab.queryState.sort, current.columnIndex == columnIndex {
            if current.ascending {
                tab.queryState.sort = TableSort(columnIndex: columnIndex, columnName: col.name, ascending: false)
            } else {
                tab.queryState.sort = nil
            }
        } else {
            tab.queryState.sort = TableSort(columnIndex: columnIndex, columnName: col.name, ascending: true)
        }
        applyCurrentQuery(for: tab)
    }

    func addFilter(for tab: WorkspaceTab, columnIndex: Int? = nil, op: FilterOperator = .contains, value: String = "") {
        guard !tab.columns.isEmpty else { return }
        let idx = min(max(0, columnIndex ?? tab.selectedColumnIndex ?? 0), tab.columns.count - 1)
        let col = tab.columns[idx]
        tab.queryState.filters.append(FilterCondition(columnIndex: idx, columnName: col.name, op: op, value: value))
        tab.isFilterBarVisible = true
        if !value.isEmpty || !op.requiresValue {
            applyCurrentQuery(for: tab)
        }
    }

    // MARK: - Selection & Inspector

    func selectCell(
        rowIndex: Int?,
        columnIndex: Int?,
        rowIndexes: IndexSet = [],
        for tab: WorkspaceTab,
        syncToTable: Bool = false
    ) {
        tab.selectedRowIndexes = rowIndexes
        tab.selectedRowIndex = rowIndex
        if let columnIndex {
            tab.selectedColumnIndex = columnIndex
        } else if tab.selectedColumnIndex == nil && !tab.columns.isEmpty {
            tab.selectedColumnIndex = 0
        }

        if let rowIndex {
            if let cached = tab.cachedRow(at: rowIndex) {
                tab.selectedRowData = cached
            } else {
                // Not the last row's data: an edit would go to that row.
                tab.selectedRowData = nil
                requestPageIfNeeded(globalRowIndex: rowIndex, for: tab)
            }
        } else {
            tab.selectedRowData = nil
        }

        if syncToTable {
            tab.selectionRevision &+= 1
        }

        if settings.autoComputeStatsOnInspect, activeInspectorTab == .stats, let colIdx = tab.selectedColumnIndex {
            loadColumnStatsInBackground(columnIndex: colIdx, for: tab)
        }
    }

    func loadColumnStatsInBackground(columnIndex: Int, for tab: WorkspaceTab, force: Bool = false, exact: Bool = false) {
        guard columnIndex >= 0, columnIndex < tab.columns.count,
              let source = source(for: tab.sourceID) else { return }
        if !force && !exact && tab.columnStatistics[columnIndex] != nil { return }

        tab.statsTask?.cancel()
        tab.isLoadingStats = true
        let col = tab.columns[columnIndex]
        let tableRef = tab.table
        tab.statsTask = Task { [weak tab, weak source] in
            guard let tab, let source else { return }
            do {
                let stats = try await source.session.computeColumnStatistics(table: tableRef, column: col, exact: exact)
                guard !Task.isCancelled else { return }
                tab.columnStatistics[columnIndex] = stats
                tab.isLoadingStats = false
            } catch {
                if !Task.isCancelled {
                    tab.isLoadingStats = false
                }
            }
        }
    }

    func loadColumnStats(columnIndex: Int, for tab: WorkspaceTab, force: Bool = false, exact: Bool = false) async {
        loadColumnStatsInBackground(columnIndex: columnIndex, for: tab, force: force, exact: exact)
    }

    // MARK: - Inline Editing & Save

    /// Saves an edit. `row` is the row that was on screen when editing began: a sort, a filter or another edit may
    /// have put a different row at `rowIndex` since.
    func commitCellEdit(rowIndex: Int, columnIndex: Int, newText: String, for tab: WorkspaceTab, row startedOn: MegaDBEngine.TableRow? = nil) async {
        guard let source = source(for: tab.sourceID),
              columnIndex >= 0, columnIndex < tab.columns.count else { return }
        let col = tab.columns[columnIndex]
        let existingRow = startedOn ?? tab.cachedRow(at: rowIndex) ?? tab.selectedRowData.flatMap { $0.rowIndex == rowIndex ? $0 : nil }
        guard let row = existingRow else { return }

        let newValue: CellValue
        if newText.isEmpty {
            newValue = .null
        } else if source.format == .csv || source.format == .tsv {
            // A text file keeps what was typed: 007 and 1.50 stay as they are.
            newValue = .string(newText)
        } else {
            switch col.inferredType {
            case .integer: newValue = Int64(newText).map(CellValue.integer) ?? .string(newText)
            case .real:
                // Text when a Double can't hold every digit (DECIMAL); the database converts it to the column's type.
                let exact = Double(newText).flatMap { Decimal(string: newText, locale: Locale(identifier: "en_US_POSIX")) == Decimal(string: String($0), locale: Locale(identifier: "en_US_POSIX")) ? $0 : nil }
                newValue = exact.map(CellValue.real) ?? .string(newText)
            case .boolean:
                let lower = newText.lowercased()
                if lower == "true" || lower == "1" { newValue = .boolean(true) }
                else if lower == "false" || lower == "0" { newValue = .boolean(false) }
                else { newValue = .string(newText) }
            default: newValue = .string(newText)
            }
        }

        do {
            try await source.session.updateCell(table: tab.table, column: col, row: row, newValue: newValue)
            await refreshUnsavedEdits(tab: tab, source: source)
            let page = rowIndex / WorkspaceTab.pageSize
            tab.pageCache.removeValue(forKey: page)
            await prefetchPage(pageIndex: page, for: tab, source: source)
            if let refreshed = tab.cachedRow(at: rowIndex) {
                tab.selectedRowData = refreshed
            }
            showToast(source.format == .csv || source.format == .tsv ? "Cell edited (unsaved)" : "Saved edit")
        } catch {
            bannerError = error.localizedDescription
        }
    }

    func insertRow(for tab: WorkspaceTab) async {
        guard let source = source(for: tab.sourceID) else { return }
        do {
            try await source.session.insertRow(table: tab.table, columns: tab.columns)
            await refreshUnsavedEdits(tab: tab, source: source)
            tab.totalRowCount += 1
            tab.rowCountRevision &+= 1
            let lastRow = max(0, tab.totalRowCount - 1)
            let page = lastRow / WorkspaceTab.pageSize
            tab.pageCache.removeValue(forKey: page)
            await prefetchPage(pageIndex: page, for: tab, source: source)
            jumpToGlobalRow(lastRow, for: tab)
            showToast("Inserted row")
        } catch {
            bannerError = error.localizedDescription
        }
    }

    func deleteRow(at globalRowIndex: Int, for tab: WorkspaceTab, row chosen: MegaDBEngine.TableRow? = nil) async {
        guard let source = source(for: tab.sourceID),
              let row = chosen ?? tab.cachedRow(at: globalRowIndex) else { return }
        do {
            try await source.session.deleteRow(table: tab.table, row: row)
            tab.totalRowCount = max(0, tab.totalRowCount - 1)
            tab.invalidatePages()
            await prefetchPage(pageIndex: globalRowIndex / WorkspaceTab.pageSize, for: tab, source: source)
            showToast("Deleted row")
        } catch {
            bannerError = error.localizedDescription
        }
    }

    func savePendingCSVEdits(for tab: WorkspaceTab, saveAs: Bool = false) async {
        guard let source = source(for: tab.sourceID) else { return }
        var targetURL: URL?
        if saveAs {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = source.url.lastPathComponent
            guard panel.runModal() == .OK, let chosen = panel.url else { return }
            targetURL = chosen
        }
        do {
            try await source.session.savePendingCSVEdits(to: targetURL)
            await refreshUnsavedEdits(tab: tab, source: source)
            if targetURL == nil {
                // The file on disk is new: index it again, and search it again if a search or sort is on.
                source.cancelIndexing()
                await loadTableMetadataAndFirstPage(tab: tab, source: source)
                startCSVIndexing(for: tab, source: source)
                if tab.queryState.isFiltered || tab.queryState.sort != nil { applyCurrentQuery(for: tab) }
            }
            showToast("Saved file")
        } catch {
            bannerError = error.localizedDescription
        }
    }

    func revertPendingCSVEdits(for tab: WorkspaceTab) async {
        guard let source = source(for: tab.sourceID) else { return }
        await source.session.revertPendingCSVEdits()
        await refreshUnsavedEdits(tab: tab, source: source)
        let (count, exact) = (try? await source.session.fastEstimatedRowCount(for: tab.table, columns: tab.columns, query: tab.queryState)) ?? (tab.totalRowCount, tab.isRowCountExact)
        tab.totalRowCount = count
        tab.isRowCountExact = exact
        tab.invalidatePages()
        await prefetchPage(pageIndex: 0, for: tab, source: source)
        showToast("Reverted edits")
    }

    func updateCSVOptions(_ newOptions: CSVParseOptions, for tab: WorkspaceTab) async {
        guard let source = source(for: tab.sourceID) else { return }
        source.cancelIndexing()
        await source.session.updateCSVOptions(newOptions)
        await refreshUnsavedEdits(tab: tab, source: source)
        tab.csvOptions = newOptions
        await loadTableMetadataAndFirstPage(tab: tab, source: source)
        startCSVIndexing(for: tab, source: source)
    }

    private func startCSVIndexing(for tab: WorkspaceTab, source: OpenedSource) {
        source.indexTask = Task { [weak source, weak tab] in
            guard let source, let tab else { return }
            try? await source.session.prepareIndex { progress in
                Task { @MainActor in
                    source.indexingProgress = progress
                    if !tab.queryState.isFiltered && tab.queryState.sort == nil {
                        tab.totalRowCount = progress.indexedRows
                        tab.isRowCountExact = progress.isComplete
                        tab.rowCountRevision &+= 1
                    }
                }
            }
        }
    }

    // MARK: - SQL Console & Raw SQL

    func cancelSQL(for tab: WorkspaceTab) {
        tab.sqlTask?.cancel()
        tab.sqlTask = nil
        tab.isRunningSQL = false
    }

    func runSQL(for tab: WorkspaceTab) async {
        guard let source = source(for: tab.sourceID) else { return }
        let query = tab.sqlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        tab.sqlTask?.cancel()
        tab.isRunningSQL = true
        tab.sqlError = nil

        let limit = settings.sqlResultRowLimit
        let task = Task { [weak tab, weak source] in
            guard let tab, let source else { return }
            do {
                let result = try await source.session.executeSQL(query, maxRows: limit)
                guard !Task.isCancelled else { return }
                tab.sqlResult = result
                tab.isRunningSQL = false
            } catch {
                if !Task.isCancelled {
                    tab.sqlError = error.localizedDescription
                    tab.isRunningSQL = false
                }
            }
        }
        tab.sqlTask = task
        await task.value
    }

    func saveQuery(title: String, sql: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = trimmed.isEmpty ? "Query \(savedQueries.count + 1)" : trimmed
        savedQueries.insert(SavedSQLQuery(title: finalTitle, sql: sql), at: 0)
        persistSavedQueries()
        showToast("Saved query “\(finalTitle)”")
    }

    func deleteSavedQuery(_ query: SavedSQLQuery) {
        savedQueries.removeAll { $0.id == query.id }
        persistSavedQueries()
    }

    func loadNextRawSQLChunk(tab: WorkspaceTab, source: OpenedSource) async {
        guard !tab.rawSQLIsEOF else { return }
        if let slice = await source.session.readRawSQLSlice(byteOffset: tab.rawSQLNextOffset, maxBytes: 256 * 1024) {
            tab.rawSQLText.append(slice.text)
            tab.rawSQLNextOffset = slice.nextOffset
            tab.rawSQLIsEOF = slice.isEOF
        }
    }

    // MARK: - Export

    func exportData(format: ExportFormat, selectedRowsOnly: Bool, for tab: WorkspaceTab) async {
        guard let source = source(for: tab.sourceID) else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(tab.table.name).\(format.fileExtension)"
        guard panel.runModal() == .OK, let destURL = panel.url else { return }

        do {
            let cols = tab.columns
            if selectedRowsOnly && !tab.selectedRowIndexes.isEmpty {
                let indexes = Array(tab.selectedRowIndexes).sorted()
                var selectedRows: [MegaDBEngine.TableRow] = []
                for idx in indexes {
                    if let cached = tab.cachedRow(at: idx) {
                        selectedRows.append(cached)
                    } else {
                        let fetched = try await source.session.fetchRows(for: tab.table, columns: cols, range: idx..<(idx + 1), query: tab.queryState)
                        if let first = fetched.first { selectedRows.append(first) }
                    }
                }
                let snapshot = selectedRows
                try await DataExporter.export(
                    columns: cols, rowCount: snapshot.count, tableName: tab.table.name,
                    format: format, destinationURL: destURL
                ) { range in Array(snapshot[range]) }
            } else {
                let table = tab.table
                let query = tab.queryState
                let session = source.session
                try await session.export(table: table, columns: cols, query: query, format: format, to: destURL)
            }
            showToast("Exported \(format.rawValue) to \(destURL.lastPathComponent)")
        } catch {
            bannerError = error.localizedDescription
        }
    }

    // MARK: - Sample Dataset

    func openSampleDataset() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MegaDB-Samples", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbURL = dir.appendingPathComponent("megadb_sample_analytics.sqlite")

        if !FileManager.default.fileExists(atPath: dbURL.path) {
            do {
                let sqlite = try SQLiteEngine.createNew(at: dbURL)
                try await sqlite.executeScript("""
                CREATE TABLE transactions (
                    transaction_id INTEGER PRIMARY KEY,
                    occurred_at TEXT NOT NULL,
                    customer_name TEXT NOT NULL,
                    region TEXT NOT NULL,
                    plan_tier TEXT NOT NULL,
                    amount_usd REAL NOT NULL,
                    currency TEXT NOT NULL,
                    status TEXT NOT NULL,
                    payment_method TEXT NOT NULL,
                    metadata_json TEXT
                );
                CREATE TABLE customers (
                    customer_id INTEGER PRIMARY KEY,
                    full_name TEXT NOT NULL,
                    email TEXT NOT NULL,
                    company TEXT NOT NULL,
                    country TEXT NOT NULL,
                    created_at TEXT NOT NULL,
                    is_active INTEGER NOT NULL
                );
                CREATE VIEW regional_revenue AS
                SELECT region, COUNT(*) AS orders, ROUND(SUM(amount_usd), 2) AS total_usd
                FROM transactions
                GROUP BY region
                ORDER BY total_usd DESC;
                """)

                let regions = ["North America", "Europe", "Asia-Pacific", "South Asia", "Latin America"]
                let tiers = ["Starter", "Pro", "Team", "Enterprise"]
                let statuses = ["Completed", "Completed", "Completed", "Pending", "Refunded"]
                let methods = ["Apple Pay", "Visa ••4242", "Wire Transfer", "SEPA Direct"]
                let names = [
                    "Amina Rahman", "Lucas Lindqvist", "Kenji Takahashi", "Sofia Morales",
                    "Nadia Chowdhury", "Daniel Okafor", "Claire Beaumont", "Rohan Deshmukh",
                    "Elena Popescu", "Marcus Vance"
                ]

                var batch = "BEGIN TRANSACTION;\n"
                for i in 1...1_500 {
                    let name = names[i % names.count]
                    let region = regions[i % regions.count]
                    let tier = tiers[i % tiers.count]
                    let status = statuses[i % statuses.count]
                    let method = methods[i % methods.count]
                    let amount = Double((i * 37) % 1450) + 19.0
                    let day = String(format: "2026-%02d-%02d %02d:%02d:00", (i % 12) + 1, (i % 28) + 1, i % 24, i % 60)
                    let meta = "{\"invoice\":\"INV-\(10000 + i)\",\"seats\":\((i % 25) + 1),\"autoRenew\":true}"
                    batch += "INSERT INTO transactions VALUES (\(i), '\(day)', '\(name)', '\(region)', '\(tier)', \(amount), 'USD', '\(status)', '\(method)', '\(meta)');\n"
                }
                for c in 1...200 {
                    let name = names[c % names.count]
                    let slug = name.lowercased().replacingOccurrences(of: " ", with: ".")
                    let active = c % 9 == 0 ? 0 : 1
                    batch += "INSERT INTO customers VALUES (\(c), '\(name)', '\(slug)\(c)@example.com', 'Studio \(c)', '\(regions[c % regions.count])', '2026-01-\(String(format: "%02d", (c % 28) + 1))', \(active));\n"
                }
                batch += "COMMIT;"
                try await sqlite.executeScript(batch)
            } catch {
                bannerError = error.localizedDescription
                return
            }
        }
        await openFile(url: dbURL)
    }

    // MARK: - Helpers

    func showToast(_ message: String) {
        toastMessage = message
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.4))
            if self?.toastMessage == message { self?.toastMessage = nil }
        }
    }

    private func recordRecentFile(_ url: URL) {
        guard settings.rememberRecentFiles else { return }
        recentFileURLs.removeAll { $0.standardizedFileURL == url.standardizedFileURL }
        recentFileURLs.insert(url, at: 0)
        if recentFileURLs.count > 8 { recentFileURLs = Array(recentFileURLs.prefix(8)) }
        UserDefaults.standard.set(recentFileURLs.map(\.path), forKey: Self.recentFilesKey)
    }

    private func loadPersistedMetadata() {
        if let paths = UserDefaults.standard.stringArray(forKey: Self.recentFilesKey) {
            recentFileURLs = paths.map { URL(fileURLWithPath: $0) }
                .filter { FileManager.default.fileExists(atPath: $0.path) }
        }
        if let data = UserDefaults.standard.data(forKey: Self.savedQueriesKey),
           let decoded = try? JSONDecoder().decode([SavedSQLQuery].self, from: data) {
            savedQueries = decoded
        }
    }

    private func persistSavedQueries() {
        if let encoded = try? JSONEncoder().encode(savedQueries) {
            UserDefaults.standard.set(encoded, forKey: Self.savedQueriesKey)
        }
    }
}

// MARK: - Unsaved Edits

@MainActor
enum UnsavedEditsAlert {
    enum Choice { case save, discard, cancel }

    static func run(files: [String]) -> Choice {
        let alert = NSAlert()
        alert.messageText = files.count == 1 ? "Save the changes to “\(files[0])”?" : "Save the changes to \(files.count) files?"
        alert.informativeText = "Your edits are lost if you don’t save them."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Don’t Save").hasDestructiveAction = true
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .save
        case .alertThirdButtonReturn: return .discard
        default: return .cancel
        }
    }
}
