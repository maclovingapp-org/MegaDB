import AppKit
import MegaDBEngine
import SwiftUI

/// Observed horizontal overflow state driving Macloving's state-driven table edge fades.
struct HorizontalOverflowState: Equatable {
    var showLeadingFade: Bool = false
    var showTrailingFade: Bool = false
}

/// 120 Hz virtualized AppKit NSTableView engineered for 50 GB / 500M-row tables:
/// - Incremental `reloadData(forRowIndexes:columnIndexes:)` on page arrival (zero full-table flicker)
/// - `noteNumberOfRowsChanged()` as background indexing grows row counts (zero scroll stutter)
/// - Automatic 100K-row virtual windowing so AppKit geometry never loses precision on 500M rows
/// - Exact cell-click tracking (updates Inspector even when clicking another column on the same row)
/// - Polished Macloving inset rounded row highlights, separator suppression, and padded header cells
struct MegaTableView: NSViewRepresentable {
    let tab: WorkspaceTab
    let store: WorkspaceStore
    let isEditable: Bool
    let showRowNumbers: Bool
    let alternatingRows: Bool
    let monospaceCells: Bool
    let fontSize: Double
    let structuralRevision: Int
    let rowCountRevision: Int
    let pageLoadRevision: Int
    let selectionRevision: Int
    @Binding var horizontalOverflow: HorizontalOverflowState

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .controlBackgroundColor
        scrollView.borderType = .noBorder

        let tableView = MegaNSTableView()
        tableView.style = .plain
        // Custom inset zebra striping inside MegaTableRowView prevents stripes from bleeding past rounded selection corners.
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.allowsMultipleSelection = true
        tableView.allowsColumnSelection = false
        tableView.allowsColumnReordering = true
        tableView.allowsColumnResizing = true
        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        tableView.rowHeight = 27
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.gridStyleMask = []
        tableView.backgroundColor = .controlBackgroundColor

        let header = MegaTableHeaderView(frame: NSRect(x: 0, y: 0, width: 400, height: 28))
        tableView.headerView = header

        tableView.delegate = context.coordinator
        tableView.dataSource = context.coordinator
        tableView.action = #selector(Coordinator.handleSingleClick(_:))
        tableView.doubleAction = #selector(Coordinator.handleDoubleClick(_:))
        tableView.target = context.coordinator
        tableView.hoverCallback = { [weak coordinator = context.coordinator] row in
            coordinator?.updateHoveredRow(row)
        }
        tableView.copyCallback = { [weak coordinator = context.coordinator] copyFullRow in
            coordinator?.copySelection(fullRow: copyFullRow)
        }

        let menu = NSMenu()
        menu.delegate = context.coordinator
        tableView.menu = menu

        scrollView.documentView = tableView
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.postsFrameChangedNotifications = true

        context.coordinator.scrollView = scrollView
        context.coordinator.tableView = tableView
        context.coordinator.installObservers(for: scrollView)
        context.coordinator.syncColumns(force: true)
        context.coordinator.syncSelectionFromStore()

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coord = context.coordinator
        coord.parent = self
        guard let tableView = coord.tableView else { return }

        let columnsChanged = coord.syncColumns(force: false)
        coord.fitRowNumberColumn()
        let styleChanged = coord.lastStyleSignature != styleSignature
        let structChanged = coord.lastStructuralRevision != structuralRevision
        let countChanged = coord.lastRowCountRevision != rowCountRevision || coord.lastWindowRowCount != tab.windowRowCount
        let pageChanged = coord.lastPageLoadRevision != pageLoadRevision
        let selectionChanged = coord.lastSelectionRevision != selectionRevision

        if columnsChanged || styleChanged || structChanged {
            coord.lastStyleSignature = styleSignature
            coord.lastStructuralRevision = structuralRevision
            coord.lastRowCountRevision = rowCountRevision
            coord.lastPageLoadRevision = pageLoadRevision
            coord.lastSelectionRevision = selectionRevision
            coord.lastWindowRowCount = tab.windowRowCount

            tableView.reloadData()
            coord.updateSortIndicator()
            coord.syncSelectionFromStore()
            coord.triggerVisiblePrefetch()
        } else {
            if countChanged {
                let windowRowsChanged = coord.lastWindowRowCount != tab.windowRowCount
                coord.lastRowCountRevision = rowCountRevision
                coord.lastWindowRowCount = tab.windowRowCount
                // Only notify NSTableView when the active 100K window's row count actually changed.
                // Once a 93M-row CSV passes 100K indexed rows, scrolling receives ZERO layout churn!
                if windowRowsChanged {
                    tableView.noteNumberOfRowsChanged()
                }
            }

            if pageChanged {
                coord.lastPageLoadRevision = pageLoadRevision
                if let globalRange = tab.lastLoadedGlobalRange {
                    let localStart = max(0, globalRange.lowerBound - tab.windowStartRow)
                    let localEnd = min(tab.windowRowCount, globalRange.upperBound - tab.windowStartRow)
                    if localStart < localEnd {
                        let visible = tableView.rows(in: tableView.visibleRect)
                        let visStart = max(localStart, visible.location)
                        let visEnd = min(localEnd, visible.location + visible.length)
                        if visStart < visEnd {
                            let rowSet = IndexSet(integersIn: visStart..<visEnd)
                            let colSet = IndexSet(integersIn: 0..<tableView.numberOfColumns)
                            tableView.reloadData(forRowIndexes: rowSet, columnIndexes: colSet)
                        }
                    }
                }
            }

            if selectionChanged {
                coord.lastSelectionRevision = selectionRevision
                coord.syncSelectionFromStore()
            }
        }

        // Handle Go to Row requests (global 0-based index -> local window row)
        if let req = tab.scrollToRowRequest, coord.lastHandledScrollID != req.id {
            coord.lastHandledScrollID = req.id
            let localRow = req.row - tab.windowStartRow
            if localRow >= 0 && localRow < tab.windowRowCount {
                tableView.scrollRowToVisible(localRow)
                coord.suppressSelectionCallback = true
                tableView.selectRowIndexes(IndexSet(integer: localRow), byExtendingSelection: false)
                coord.suppressSelectionCallback = false
                store.selectCell(
                    rowIndex: req.row,
                    columnIndex: tab.selectedColumnIndex ?? 0,
                    rowIndexes: IndexSet(integer: req.row),
                    for: tab
                )
                coord.refreshVisibleRowHighlights()
            }
        }

        coord.recomputeHorizontalOverflow()
    }

    private var styleSignature: String {
        "\(showRowNumbers)|\(alternatingRows)|\(monospaceCells)|\(fontSize)|\(tab.hiddenColumnIndices.sorted())"
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, NSMenuDelegate {
        var parent: MegaTableView
        weak var scrollView: NSScrollView?
        weak var tableView: MegaNSTableView?

        var lastColumnIDs: [String] = []
        var lastWindowRowCount: Int = -1
        var lastStructuralRevision: Int = -1
        var lastRowCountRevision: Int = -1
        var lastPageLoadRevision: Int = -1
        var lastSelectionRevision: Int = -1
        var lastStyleSignature: String = ""
        var lastHandledScrollID: UUID?
        var hoveredRow: Int = -1
        var suppressSelectionCallback = false

        private nonisolated(unsafe) var observers: [NSObjectProtocol] = []
        private var lastReportedOverflow = HorizontalOverflowState()
        private var lastPrefetchedRange: Range<Int> = 0..<0

        /// The width `fitRowNumberColumn` last worked out, so it leaves the column alone until that changes.
        private var fittedRowNumberWidth: CGFloat = 0
        static let rowNumberColumnID = NSUserInterfaceItemIdentifier("__megadb_rownum__")

        init(parent: MegaTableView) {
            self.parent = parent
        }

        deinit {
            for obs in observers {
                NotificationCenter.default.removeObserver(obs)
            }
        }

        func installObservers(for scrollView: NSScrollView) {
            let boundsObs = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.recomputeHorizontalOverflow()
                    self?.triggerVisiblePrefetch()
                }
            }
            let frameObs = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: scrollView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.recomputeHorizontalOverflow()
                    self?.triggerVisiblePrefetch()
                }
            }
            observers.append(contentsOf: [boundsObs, frameObs])
        }

        func triggerVisiblePrefetch() {
            guard let tableView, parent.tab.windowRowCount > 0 else { return }
            let visible = tableView.rows(in: tableView.visibleRect)
            guard visible.length > 0 else { return }
            let globalStart = parent.tab.windowStartRow + max(0, visible.location)
            let globalEnd = min(parent.tab.totalRowCount, globalStart + visible.length)
            guard globalStart < globalEnd else { return }
            let range = globalStart..<globalEnd
            if range != lastPrefetchedRange {
                lastPrefetchedRange = range
                parent.store.updateVisibleRows(range, for: parent.tab)
            }
        }

        func syncSelectionFromStore() {
            guard let tableView else { return }
            let windowStart = parent.tab.windowStartRow
            let windowCount = parent.tab.windowRowCount
            var localIndexes = IndexSet()
            for globalRow in parent.tab.selectedRowIndexes {
                let local = globalRow - windowStart
                if local >= 0 && local < windowCount {
                    localIndexes.insert(local)
                }
            }
            suppressSelectionCallback = true
            tableView.selectRowIndexes(localIndexes, byExtendingSelection: false)
            suppressSelectionCallback = false
            refreshVisibleRowHighlights()
        }

        /// Makes the row number column wide enough for the last row's number at the current text size. Background
        /// indexing keeps raising the row count, so this runs on every update and only acts when more room is needed
        /// or the text size changes; otherwise a width the person dragged to stays.
        func fitRowNumberColumn() {
            guard let column = tableView?.tableColumn(withIdentifier: Self.rowNumberColumnID) else { return }
            let font = NSFont.monospacedDigitSystemFont(ofSize: CGFloat(parent.fontSize), weight: .regular)
            // Every digit is equally wide, so the last row's number is the widest.
            let text = max(1, parent.tab.totalRowCount).formatted() as NSString
            let needed = ceil(text.size(withAttributes: [.font: font]).width) + MegaCellView.horizontalPadding * 2 + 6
            guard needed != fittedRowNumberWidth else { return }
            fittedRowNumberWidth = needed
            column.minWidth = max(50, needed)
            column.maxWidth = max(115, needed + 40)
            column.width = max(64, needed)
        }

        @discardableResult
        func syncColumns(force: Bool) -> Bool {
            guard let tableView else { return false }
            let visibleCols = parent.tab.columns.filter { !parent.tab.hiddenColumnIndices.contains($0.index) }
            var desiredIDs: [String] = []
            if parent.showRowNumbers { desiredIDs.append(Self.rowNumberColumnID.rawValue) }
            desiredIDs.append(contentsOf: visibleCols.map { "col_\($0.index)_\($0.name)" })

            if !force && desiredIDs == lastColumnIDs {
                return false
            }
            lastColumnIDs = desiredIDs

            for existing in tableView.tableColumns {
                tableView.removeTableColumn(existing)
            }

            if parent.showRowNumbers {
                let col = NSTableColumn(identifier: Self.rowNumberColumnID)
                let cell = MegaHeaderCell(title: "#", alignment: .right)
                col.headerCell = cell
                col.resizingMask = .userResizingMask
                tableView.addTableColumn(col)
                fittedRowNumberWidth = 0
                fitRowNumberColumn()
            }

            for descriptor in visibleCols {
                let id = NSUserInterfaceItemIdentifier("col_\(descriptor.index)_\(descriptor.name)")
                let col = NSTableColumn(identifier: id)
                let isNumeric = descriptor.inferredType == .integer || descriptor.inferredType == .real
                col.headerCell = MegaHeaderCell(title: descriptor.name, alignment: isNumeric ? .right : .left)
                col.minWidth = 84
                col.maxWidth = 1200
                col.width = defaultWidth(for: descriptor)
                col.resizingMask = .userResizingMask
                col.headerToolTip = "\(descriptor.name) (\(descriptor.effectiveTypeLabel))"
                tableView.addTableColumn(col)
            }

            updateSortIndicator()
            recomputeHorizontalOverflow()
            return true
        }

        private func defaultWidth(for col: ColumnDescriptor) -> CGFloat {
            let nameWidth = CGFloat(col.name.count) * 8.4 + 40
            switch col.inferredType {
            case .integer, .real, .boolean: return min(max(nameWidth, 108), 165)
            case .date: return min(max(nameWidth, 165), 210)
            case .json: return min(max(nameWidth, 240), 340)
            default: return min(max(nameWidth, 148), 240)
            }
        }

        func updateSortIndicator() {
            guard let tableView else { return }
            let sort = parent.tab.queryState.sort
            for col in tableView.tableColumns {
                if let colIdx = columnIndex(from: col.identifier), let sort, sort.columnIndex == colIdx {
                    let sym = sort.ascending ? "chevron.up" : "chevron.down"
                    let img = NSImage(systemSymbolName: sym, accessibilityDescription: sort.ascending ? "Sorted ascending" : "Sorted descending")
                    tableView.setIndicatorImage(img, in: col)
                } else {
                    tableView.setIndicatorImage(nil, in: col)
                }
            }
        }

        func recomputeHorizontalOverflow() {
            guard let scrollView, let documentView = scrollView.documentView else { return }
            let contentWidth = documentView.frame.width
            let visibleRect = scrollView.documentVisibleRect
            let viewportWidth = visibleRect.width
            let maxOffset = max(0, contentWidth - viewportWidth)
            let tolerance: CGFloat = 1.5
            let clampedOffset = min(max(0, visibleRect.minX), maxOffset)

            let next = HorizontalOverflowState(
                showLeadingFade: maxOffset > tolerance && clampedOffset > tolerance,
                showTrailingFade: maxOffset > tolerance && clampedOffset < (maxOffset - tolerance)
            )
            if next != lastReportedOverflow {
                lastReportedOverflow = next
                DispatchQueue.main.async { [weak self] in
                    self?.parent.horizontalOverflow = next
                }
            }
        }

        // MARK: - NSTableViewDataSource

        func numberOfRows(in tableView: NSTableView) -> Int {
            parent.tab.windowRowCount
        }

        // MARK: - NSTableViewDelegate

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let id = NSUserInterfaceItemIdentifier("MegaTableRowView")
            let rowView = (tableView.makeView(withIdentifier: id, owner: self) as? MegaTableRowView) ?? MegaTableRowView()
            rowView.identifier = id
            rowView.rowIndex = row
            rowView.usesAlternatingTint = parent.alternatingRows
            rowView.isHoveredRow = (row == hoveredRow)
            rowView.suppressBottomSeparator = shouldSuppressSeparator(between: row, and: row + 1, in: tableView)
            return rowView
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn else { return nil }
            let isRowNum = tableColumn.identifier == Self.rowNumberColumnID
            let globalRow = parent.tab.windowStartRow + row

            let cellID = NSUserInterfaceItemIdentifier(isRowNum ? "RowNumCell" : "DataCell")
            let cell: MegaCellView
            if let reused = tableView.makeView(withIdentifier: cellID, owner: self) as? MegaCellView {
                cell = reused
            } else {
                cell = MegaCellView(isRowNumber: isRowNum)
                cell.identifier = cellID
            }

            let font: NSFont = (isRowNum || parent.monospaceCells)
                ? NSFont.monospacedDigitSystemFont(ofSize: CGFloat(parent.fontSize), weight: .regular)
                : NSFont.systemFont(ofSize: CGFloat(parent.fontSize), weight: .regular)
            cell.label.font = font
            cell.label.isEditable = false
            cell.label.delegate = self

            if isRowNum {
                cell.label.stringValue = (globalRow + 1).formatted()
                cell.label.alignment = .right
                cell.label.textColor = .tertiaryLabelColor
                cell.isActiveInspectedCell = false
                return cell
            }

            guard let colIdx = columnIndex(from: tableColumn.identifier) else {
                cell.label.stringValue = ""
                cell.isActiveInspectedCell = false
                return cell
            }

            cell.isActiveInspectedCell = (parent.tab.selectedRowIndex == globalRow && parent.tab.selectedColumnIndex == colIdx)

            if let rowData = parent.tab.cachedRow(at: globalRow) {
                let value = colIdx < rowData.values.count ? rowData.values[colIdx] : .null
                if value.isNull {
                    cell.label.stringValue = "NULL"
                    cell.label.textColor = .tertiaryLabelColor
                } else {
                    cell.label.stringValue = value.tableCellPreview
                    cell.label.textColor = .labelColor
                }
                let colType = colIdx < parent.tab.columns.count ? parent.tab.columns[colIdx].inferredType : .text
                if colType == .integer || colType == .real {
                    cell.label.alignment = .right
                    cell.label.font = NSFont.monospacedDigitSystemFont(ofSize: CGFloat(parent.fontSize), weight: .regular)
                } else {
                    cell.label.alignment = .left
                }
            } else {
                cell.label.stringValue = ""
                cell.label.textColor = .tertiaryLabelColor
                cell.label.alignment = .left
                parent.store.requestPageIfNeeded(globalRowIndex: globalRow, for: parent.tab)
            }

            return cell
        }

        func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
            guard let colIdx = columnIndex(from: tableColumn.identifier) else { return }
            parent.store.toggleSort(columnIndex: colIdx, for: parent.tab)
        }

        func tableViewColumnDidResize(_ notification: Notification) {
            recomputeHorizontalOverflow()
        }

        func handleCellClick(localRow: Int, tableColumnIndex: Int) {
            guard let tableView, localRow >= 0, localRow < parent.tab.windowRowCount else { return }
            let globalRow = parent.tab.windowStartRow + localRow
            let dataColIdx: Int?
            if tableColumnIndex >= 0, tableColumnIndex < tableView.tableColumns.count {
                dataColIdx = columnIndex(from: tableView.tableColumns[tableColumnIndex].identifier)
            } else {
                dataColIdx = nil
            }
            guard let dataColIdx else { return }

            let prevRow = parent.tab.selectedRowIndex
            let prevCol = parent.tab.selectedColumnIndex
            if prevRow != globalRow || prevCol != dataColIdx {
                var globalSel = IndexSet()
                for local in tableView.selectedRowIndexes { globalSel.insert(parent.tab.windowStartRow + local) }
                if globalSel.isEmpty { globalSel.insert(globalRow) }
                parent.store.selectCell(rowIndex: globalRow, columnIndex: dataColIdx, rowIndexes: globalSel, for: parent.tab)
                refreshActiveCellRing(previousGlobalRow: prevRow, currentGlobalRow: globalRow)
            }
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard let tableView, !suppressSelectionCallback else { return }
            refreshVisibleRowHighlights()

            let prevRow = parent.tab.selectedRowIndex
            let selectedLocal = tableView.selectedRow >= 0 ? tableView.selectedRow : nil
            let selectedGlobal = selectedLocal.map { parent.tab.windowStartRow + $0 }
            let clickedCol = tableView.clickedColumn
            let colIdx: Int?
            if clickedCol >= 0, clickedCol < tableView.tableColumns.count {
                colIdx = columnIndex(from: tableView.tableColumns[clickedCol].identifier) ?? parent.tab.selectedColumnIndex ?? 0
            } else {
                colIdx = parent.tab.selectedColumnIndex ?? 0
            }

            var globalSet = IndexSet()
            for local in tableView.selectedRowIndexes {
                globalSet.insert(parent.tab.windowStartRow + local)
            }
            parent.store.selectCell(
                rowIndex: selectedGlobal,
                columnIndex: colIdx,
                rowIndexes: globalSet,
                for: parent.tab
            )
            refreshActiveCellRing(previousGlobalRow: prevRow, currentGlobalRow: selectedGlobal)
        }

        private func refreshActiveCellRing(previousGlobalRow: Int?, currentGlobalRow: Int?) {
            guard let tableView else { return }
            let windowStart = parent.tab.windowStartRow
            var localRows = IndexSet()
            if let p = previousGlobalRow {
                let l = p - windowStart
                if l >= 0 && l < tableView.numberOfRows { localRows.insert(l) }
            }
            if let c = currentGlobalRow {
                let l = c - windowStart
                if l >= 0 && l < tableView.numberOfRows { localRows.insert(l) }
            }
            guard !localRows.isEmpty else { return }
            let colSet = IndexSet(integersIn: 0..<tableView.numberOfColumns)
            tableView.reloadData(forRowIndexes: localRows, columnIndexes: colSet)
        }

        // MARK: - Separator Suppression Contract (Macloving Section 5)

        func updateHoveredRow(_ newRow: Int) {
            guard newRow != hoveredRow, let tableView else { return }
            let oldRow = hoveredRow
            hoveredRow = newRow

            var rowsToRefresh = IndexSet()
            for r in [oldRow - 1, oldRow, oldRow + 1, newRow - 1, newRow, newRow + 1] where r >= 0 && r < tableView.numberOfRows {
                rowsToRefresh.insert(r)
            }
            for r in rowsToRefresh {
                if let rv = tableView.rowView(atRow: r, makeIfNecessary: false) as? MegaTableRowView {
                    rv.isHoveredRow = (r == hoveredRow)
                    rv.suppressBottomSeparator = shouldSuppressSeparator(between: r, and: r + 1, in: tableView)
                    rv.needsDisplay = true
                }
            }
        }

        func refreshVisibleRowHighlights() {
            guard let tableView else { return }
            let visible = tableView.rows(in: tableView.visibleRect)
            guard visible.length > 0 else { return }
            for r in visible.location..<(visible.location + visible.length) {
                if let rv = tableView.rowView(atRow: r, makeIfNecessary: false) as? MegaTableRowView {
                    rv.suppressBottomSeparator = shouldSuppressSeparator(between: r, and: r + 1, in: tableView)
                    rv.needsDisplay = true
                }
            }
        }

        private func shouldSuppressSeparator(between upperRow: Int, and lowerRow: Int, in tableView: NSTableView) -> Bool {
            if upperRow >= tableView.numberOfRows - 1 { return true }
            let upperHighlighted = (upperRow == hoveredRow) || tableView.isRowSelected(upperRow)
            let lowerHighlighted = (lowerRow == hoveredRow) || tableView.isRowSelected(lowerRow)
            return upperHighlighted || lowerHighlighted
        }

        // MARK: - Single Click & Inline Editing

        @objc func handleSingleClick(_ sender: Any?) {
            guard let tableView else { return }
            let localRow = tableView.clickedRow
            let col = tableView.clickedColumn
            guard localRow >= 0, col >= 0 else { return }
            handleCellClick(localRow: localRow, tableColumnIndex: col)
        }

        @objc func handleDoubleClick(_ sender: Any?) {
            guard let tableView else { return }
            let localRow = tableView.clickedRow
            let col = tableView.clickedColumn
            guard localRow >= 0, col >= 0, col < tableView.tableColumns.count else { return }
            guard let dataColIdx = columnIndex(from: tableView.tableColumns[col].identifier) else { return }
            let globalRow = parent.tab.windowStartRow + localRow

            parent.store.selectCell(rowIndex: globalRow, columnIndex: dataColIdx, rowIndexes: IndexSet(integer: globalRow), for: parent.tab)

            guard parent.isEditable else {
                parent.store.isInspectorVisible = true
                parent.store.activeInspectorTab = .cell
                return
            }

            guard let cell = tableView.view(atColumn: col, row: localRow, makeIfNecessary: false) as? MegaCellView else { return }
            let currentRaw = parent.tab.cachedRow(at: globalRow)?.values[safe: dataColIdx]?.rawStringValue ?? ""
            cell.label.stringValue = currentRaw
            cell.label.isEditable = true
            cell.editGlobalRow = globalRow
            cell.editColumnIndex = dataColIdx
            tableView.window?.makeFirstResponder(cell.label)
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard let field = obj.object as? NSTextField,
                  let cell = field.superview as? MegaCellView else { return }
            field.isEditable = false
            let globalRow = cell.editGlobalRow
            let col = cell.editColumnIndex
            guard globalRow >= 0, col >= 0 else { return }
            let editedText = field.stringValue
            let original = parent.tab.cachedRow(at: globalRow)?.values[safe: col]?.rawStringValue ?? ""
            guard editedText != original else { return }
            Task {
                await parent.store.commitCellEdit(rowIndex: globalRow, columnIndex: col, newText: editedText, for: parent.tab)
            }
        }

        // MARK: - Copy & Context Menu

        func copySelection(fullRow: Bool) {
            guard let tableView else { return }
            let localRows = tableView.selectedRowIndexes
            guard !localRows.isEmpty else { return }

            if !fullRow, localRows.count == 1, let r = localRows.first, let c = parent.tab.selectedColumnIndex,
               let val = parent.tab.cachedRow(at: parent.tab.windowStartRow + r)?.values[safe: c]?.rawStringValue {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(val, forType: .string)
                parent.store.showToast("Copied cell")
                return
            }

            var lines: [String] = []
            for localR in localRows {
                if let rowData = parent.tab.cachedRow(at: parent.tab.windowStartRow + localR) {
                    let line = rowData.values.map { cell -> String in
                        let s = cell.rawStringValue
                        if s.contains(",") || s.contains("\"") || s.contains("\n") {
                            return "\"\(s.replacingOccurrences(of: "\"", with: "\"\""))\""
                        }
                        return s
                    }.joined(separator: ",")
                    lines.append(line)
                }
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
            parent.store.showToast(localRows.count == 1 ? "Copied row" : "Copied \(localRows.count) rows")
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let tableView else { return }
            let localRow = tableView.clickedRow
            let col = tableView.clickedColumn
            guard localRow >= 0 else { return }
            let globalRow = parent.tab.windowStartRow + localRow

            let dataColIdx = (col >= 0 && col < tableView.tableColumns.count)
                ? columnIndex(from: tableView.tableColumns[col].identifier)
                : parent.tab.selectedColumnIndex

            let copyCell = NSMenuItem(title: "Copy Cell Value", action: #selector(contextCopyCell(_:)), keyEquivalent: "")
            copyCell.target = self
            copyCell.representedObject = (globalRow, dataColIdx ?? 0)
            menu.addItem(copyCell)

            let copyCSV = NSMenuItem(title: "Copy Row as CSV", action: #selector(contextCopyRowCSV(_:)), keyEquivalent: "")
            copyCSV.target = self
            copyCSV.representedObject = globalRow
            menu.addItem(copyCSV)

            let copyJSON = NSMenuItem(title: "Copy Row as JSON", action: #selector(contextCopyRowJSON(_:)), keyEquivalent: "")
            copyJSON.target = self
            copyJSON.representedObject = globalRow
            menu.addItem(copyJSON)

            menu.addItem(.separator())

            if let dataColIdx, dataColIdx < parent.tab.columns.count {
                let filterItem = NSMenuItem(title: "Filter by This Value", action: #selector(contextFilterByValue(_:)), keyEquivalent: "")
                filterItem.target = self
                filterItem.representedObject = (globalRow, dataColIdx)
                menu.addItem(filterItem)

                let inspectItem = NSMenuItem(title: "Inspect Cell", action: #selector(contextInspectCell(_:)), keyEquivalent: "")
                inspectItem.target = self
                inspectItem.representedObject = (globalRow, dataColIdx)
                menu.addItem(inspectItem)
            }

            if parent.isEditable, let source = parent.store.source(for: parent.tab.sourceID),
               source.format == .sqlite || source.format == .duckdb {
                menu.addItem(.separator())
                let delItem = NSMenuItem(title: "Delete Row", action: #selector(contextDeleteRow(_:)), keyEquivalent: "")
                delItem.target = self
                delItem.representedObject = globalRow
                menu.addItem(delItem)
            }
        }

        @objc private func contextCopyCell(_ sender: NSMenuItem) {
            guard let (row, col) = sender.representedObject as? (Int, Int),
                  let val = parent.tab.cachedRow(at: row)?.values[safe: col]?.rawStringValue else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(val, forType: .string)
            parent.store.showToast("Copied cell")
        }

        @objc private func contextCopyRowCSV(_ sender: NSMenuItem) {
            guard let row = sender.representedObject as? Int,
                  let rowData = parent.tab.cachedRow(at: row) else { return }
            let csv = rowData.values.map { $0.rawStringValue }.joined(separator: ",")
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(csv, forType: .string)
            parent.store.showToast("Copied row as CSV")
        }

        @objc private func contextCopyRowJSON(_ sender: NSMenuItem) {
            guard let row = sender.representedObject as? Int,
                  let rowData = parent.tab.cachedRow(at: row) else { return }
            var dict: [String: Any] = [:]
            for (idx, col) in parent.tab.columns.enumerated() {
                let cell = rowData.values[safe: idx] ?? .null
                dict[col.name] = cell.isNull ? NSNull() : cell.rawStringValue
            }
            if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]),
               let json = String(data: data, encoding: .utf8) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(json, forType: .string)
                parent.store.showToast("Copied row as JSON")
            }
        }

        @objc private func contextFilterByValue(_ sender: NSMenuItem) {
            guard let (row, col) = sender.representedObject as? (Int, Int),
                  let cell = parent.tab.cachedRow(at: row)?.values[safe: col] else { return }
            if cell.isNull {
                parent.store.addFilter(for: parent.tab, columnIndex: col, op: .isNull, value: "")
            } else {
                parent.store.addFilter(for: parent.tab, columnIndex: col, op: .equals, value: cell.rawStringValue)
            }
        }

        @objc private func contextInspectCell(_ sender: NSMenuItem) {
            guard let (row, col) = sender.representedObject as? (Int, Int) else { return }
            parent.store.selectCell(rowIndex: row, columnIndex: col, rowIndexes: IndexSet(integer: row), for: parent.tab, syncToTable: true)
            parent.store.isInspectorVisible = true
            parent.store.activeInspectorTab = .cell
        }

        @objc private func contextDeleteRow(_ sender: NSMenuItem) {
            guard let row = sender.representedObject as? Int else { return }
            Task { await parent.store.deleteRow(at: row, for: parent.tab) }
        }

        private func columnIndex(from id: NSUserInterfaceItemIdentifier) -> Int? {
            let raw = id.rawValue
            guard raw.hasPrefix("col_") else { return nil }
            let rest = raw.dropFirst(4)
            guard let underscore = rest.firstIndex(of: "_") else { return nil }
            return Int(rest[..<underscore])
        }
    }
}

// MARK: - Custom NSTableView, Header, RowView (Inset Zebra + Separator Suppression), CellView

final class MegaNSTableView: NSTableView {
    var hoverCallback: ((Int) -> Void)?
    var copyCallback: ((Bool) -> Void)?
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        hoverCallback?(row(at: pt))
    }

    override func mouseExited(with event: NSEvent) {
        hoverCallback?(-1)
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "c" {
            let fullRow = event.modifierFlags.contains(.shift)
            copyCallback?(fullRow)
            return
        }
        super.keyDown(with: event)
    }
}

final class MegaTableHeaderView: NSTableHeaderView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        dirtyRect.fill()
        super.draw(dirtyRect)
        let scale = window?.backingScaleFactor ?? 2.0
        let hairline = 1.0 / scale
        NSColor.separatorColor.withAlphaComponent(0.65).setFill()
        NSRect(x: bounds.minX, y: bounds.maxY - hairline, width: bounds.width, height: hairline).fill()
    }
}

final class MegaHeaderCell: NSTableHeaderCell {
    private let textAlignment: NSTextAlignment

    init(title: String, alignment: NSTextAlignment) {
        self.textAlignment = alignment
        super.init(textCell: title)
        self.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        self.textColor = .secondaryLabelColor
        self.lineBreakMode = .byTruncatingTail
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        NSColor.controlBackgroundColor.setFill()
        cellFrame.fill()

        // Subtle vertical column divider on trailing edge
        let scale = controlView.window?.backingScaleFactor ?? 2.0
        let hairline = 1.0 / scale
        NSColor.separatorColor.withAlphaComponent(0.45).setFill()
        NSRect(x: cellFrame.maxX - hairline, y: cellFrame.minY + 6, width: hairline, height: max(0, cellFrame.height - 12)).fill()

        drawInterior(withFrame: cellFrame, in: controlView)
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let insetRect = NSRect(
            x: cellFrame.minX + 10,
            y: cellFrame.minY + (cellFrame.height - 15) / 2,
            width: max(0, cellFrame.width - 20),
            height: 16
        )
        let style = NSMutableParagraphStyle()
        style.alignment = textAlignment
        style.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: style
        ]
        (stringValue as NSString).draw(in: insetRect, withAttributes: attrs)
    }
}

final class MegaTableRowView: NSTableRowView {
    var rowIndex: Int = 0
    var usesAlternatingTint: Bool = true
    var isHoveredRow: Bool = false
    var suppressBottomSeparator: Bool = false

    override func drawBackground(in dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        dirtyRect.fill()

        let insetRect = bounds.insetBy(dx: 5, dy: 1)
        if isHoveredRow && !isSelected {
            let path = NSBezierPath(roundedRect: insetRect, xRadius: 6, yRadius: 6)
            NSColor.labelColor.withAlphaComponent(0.055).setFill()
            path.fill()
        } else if usesAlternatingTint && rowIndex % 2 == 1 && !isSelected {
            let path = NSBezierPath(roundedRect: insetRect, xRadius: 6, yRadius: 6)
            NSColor.labelColor.withAlphaComponent(0.028).setFill()
            path.fill()
        }

        if !suppressBottomSeparator && !isSelected && !isHoveredRow {
            let scale = window?.backingScaleFactor ?? 2.0
            let hairline = 1.0 / scale
            let lineRect = NSRect(x: 10, y: bounds.maxY - hairline, width: max(0, bounds.width - 20), height: hairline)
            NSColor.separatorColor.withAlphaComponent(0.28).setFill()
            lineRect.fill()
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let insetRect = bounds.insetBy(dx: 5, dy: 1)
        let path = NSBezierPath(roundedRect: insetRect, xRadius: 6, yRadius: 6)
        let alpha: CGFloat = isEmphasized ? 0.16 : 0.12
        NSColor.controlAccentColor.withAlphaComponent(alpha).setFill()
        path.fill()
    }
}

final class MegaCellView: NSTableCellView {
    static let horizontalPadding: CGFloat = 10
    let label: NSTextField
    var editGlobalRow: Int = -1
    var editColumnIndex: Int = -1
    var isActiveInspectedCell: Bool = false {
        didSet {
            if oldValue != isActiveInspectedCell { needsDisplay = true }
        }
    }

    init(isRowNumber: Bool) {
        self.label = NSTextField(labelWithString: "")
        super.init(frame: .zero)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.isBordered = false
        label.drawsBackground = false
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        textField = label

        let pad = Self.horizontalPadding
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: pad),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -pad),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if isActiveInspectedCell {
            let ring = bounds.insetBy(dx: 2, dy: 2)
            let path = NSBezierPath(roundedRect: ring, xRadius: 4.5, yRadius: 4.5)
            NSColor.controlAccentColor.withAlphaComponent(0.55).setStroke()
            path.lineWidth = 1.25
            path.stroke()
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
