import AppKit
import Foundation
import MaclovingAbout
import MaclovingKit
import MaclovingOnboarding
import MegaDBEngine
import SwiftUI
import Testing
import XCTest
@testable import MegaDB

@Suite("MegaDB App Tests")
@MainActor
struct MegaDBTests {

    @Test("Macloving layout tokens satisfy geometry contracts")
    func testLayoutTokenContracts() {
        #expect(Metrics.sidebarWidth == 228)
        #expect(Metrics.containerMargin == 12)
        #expect(Metrics.containerRadius == 12)
        #expect(Metrics.sidebarRowHeight == 28)
        #expect(Metrics.sidebarRowRadius == 8)
        #expect(Metrics.sidebarIconSize == 14)
        #expect(Metrics.sidebarIconColumnWidth == 18)
        #expect(Metrics.inspectorRadius == 18)
        #expect(Metrics.inspectorGutter == 12)
        #expect(Metrics.inspectorTabTrackHeight - 2 * Metrics.inspectorTabInset == 26)
        #expect(Metrics.tableEdgeFadeWidth >= 16 && Metrics.tableEdgeFadeWidth <= 24)
    }

    @Test("Onboarding contains 3 focused pages")
    func testOnboardingStructure() {
        let pages = MegaDBOnboarding.pages()
        #expect(pages.count == 3)
        #expect(pages.first?.id == "welcome")
        #expect(pages.last?.id == "done")
    }

    @Test("Settings restoreDefaults resets preferences cleanly")
    func testSettingsRestoreDefaults() {
        let settings = AppSettingsStore.shared
        settings.showRowNumbers = false
        settings.monospaceCells = true
        settings.defaultTableFontSize = 15.0
        settings.restoreDefaults()

        #expect(settings.showRowNumbers == true)
        #expect(settings.monospaceCells == false)
        #expect(settings.defaultTableFontSize == 12.5)
    }

    @Test("WorkspaceStore opens a CSV, filters, edits, and runs SQL")
    func testWorkspaceStoreEndToEnd() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("megadb-app-test-\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try Data("id,name,score\n1,Alpha,10\n2,Beta,25\n3,Gamma,40\n".utf8).write(to: tmp)

        let store = WorkspaceStore()
        await store.openFile(url: tmp)

        let tab = try #require(store.activeTab)
        #expect(tab.columns.map(\.name) == ["id", "name", "score"])
        #expect(tab.totalRowCount == 3)

        // Commit inline edit
        await store.commitCellEdit(rowIndex: 0, columnIndex: 1, newText: "AlphaEdited", for: tab)
        #expect(tab.pendingCSVEdits == 1)
        let editedRow = tab.cachedRow(at: 0)
        #expect(editedRow?.values[1].rawStringValue == "AlphaEdited")

        // Run SQL via DuckDB analytical engine
        tab.sqlText = "SELECT name FROM data WHERE score >= 25 ORDER BY score DESC"
        await store.runSQL(for: tab)
        #expect(tab.sqlError == nil)
        #expect(tab.sqlResult?.rows.count == 2)
        #expect(tab.sqlResult?.rows.first?.values.first?.rawStringValue == "Gamma")

        if let src = store.activeSource {
            store.closeSource(src)
        }
    }

    private func openStore(_ text: String, _ name: String = "t.csv") async throws -> (WorkspaceStore, WorkspaceTab, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("megadb-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        let store = WorkspaceStore()
        await store.openFile(url: url)
        return (store, try #require(store.activeTab), url)
    }

    @Test("An edit stays with the row it was started on")
    func testEditSurvivesSorting() async throws {
        let (store, tab, _) = try await openStore("id,name\n1,Alpha\n2,Beta\n3,Gamma\n")
        let started = try #require(tab.cachedRow(at: 0))
        store.toggleSort(columnIndex: 0, for: tab)
        store.toggleSort(columnIndex: 0, for: tab)      // descending: row 0 is now Gamma
        await tab.activeQueryTask?.value
        #expect(tab.cachedRow(at: 0)?.values[1].rawStringValue == "Gamma")
        await store.commitCellEdit(rowIndex: 0, columnIndex: 1, newText: "Edited", for: tab, row: started)
        let rows = try await store.activeSource!.session.fetchRows(for: tab.table, columns: tab.columns, range: 0..<3, query: tab.queryState)
        #expect(rows.map { $0.values[1].rawStringValue } == ["Gamma", "Beta", "Edited"])
    }

    @Test("Selecting a row that isn't loaded yet doesn't keep the last row's data")
    func testSelectionOfAnUnloadedRow() async throws {
        let (store, tab, _) = try await openStore("id\n" + (0..<2_000).map { "\($0)\n" }.joined())
        await store.activeSource?.indexTask?.value
        store.selectCell(rowIndex: 0, columnIndex: 0, for: tab)
        #expect(tab.selectedRowData?.values.first?.rawStringValue == "0")
        store.selectCell(rowIndex: 1_900, columnIndex: 0, for: tab)
        #expect(tab.selectedRowData?.values.first?.rawStringValue != "0")
        await store.commitCellEdit(rowIndex: 1_000, columnIndex: 0, newText: "wrong", for: tab)
        #expect(store.activeSource?.unsavedEdits == 0, "nothing to edit: the row isn't loaded")
    }

    @Test("CSV edits keep the text as typed and are known to be unsaved")
    func testTypedTextIsKept() async throws {
        let (store, tab, url) = try await openStore("code,price\n1,2.5\n2,3.5\n")
        await store.commitCellEdit(rowIndex: 0, columnIndex: 0, newText: "007", for: tab)
        await store.commitCellEdit(rowIndex: 1, columnIndex: 1, newText: "1.50", for: tab)
        #expect(store.sourcesWithUnsavedEdits.count == 1)
        #expect(WorkspaceStore.all.contains { $0 === store })
        #expect(await store.saveAllEdits())
        #expect(store.sourcesWithUnsavedEdits.isEmpty)
        #expect(try String(contentsOf: url, encoding: .utf8) == "code,price\n007,2.5\n2,1.50\n")
    }

    @Test("Virtual windowing slices giant tables into safe 100K-row NSTableView segments")
    func testVirtualWindowing() {
        let store = WorkspaceStore()
        let tab = WorkspaceTab(sourceID: UUID(), table: TableReference(name: "giant"))
        tab.totalRowCount = 250_000

        #expect(tab.totalWindows == 3)
        #expect(tab.windowIndex == 0)
        #expect(tab.windowStartRow == 0)
        #expect(tab.windowRowCount == 100_000)

        store.setWindowIndex(1, for: tab)
        #expect(tab.windowIndex == 1)
        #expect(tab.windowStartRow == 100_000)
        #expect(tab.windowRowCount == 100_000)

        store.setWindowIndex(2, for: tab)
        #expect(tab.windowIndex == 2)
        #expect(tab.windowStartRow == 200_000)
        #expect(tab.windowRowCount == 50_000)

        // Jump directly to global row 123,456 switches back to window 1 and queues scroll
        store.jumpToGlobalRow(123_456, for: tab)
        #expect(tab.windowIndex == 1)
        #expect(tab.scrollToRowRequest?.row == 123_456)
    }

    @Test("The row number column is wide enough for the last row", arguments: [12.5, 18.0])
    func testRowNumberColumnFitsLastRow(fontSize: Double) throws {
        for rows in [100, 2_500_000, 500_000_000] {
            let tab = WorkspaceTab(sourceID: UUID(), table: TableReference(name: "giant"))
            tab.totalRowCount = rows
            let coordinator = tableView(for: tab, fontSize: fontSize).makeCoordinator()
            let table = MegaNSTableView()
            coordinator.tableView = table
            coordinator.syncColumns(force: true)
            let column = try #require(table.tableColumns.first)
            #expect(column.width >= neededWidth(row: rows, fontSize: fontSize), "\(rows) rows")
        }
    }

    @Test("The row number column grows while a file is being indexed and keeps a dragged width")
    func testRowNumberColumnFollowsIndexing() throws {
        let tab = WorkspaceTab(sourceID: UUID(), table: TableReference(name: "giant"))
        tab.totalRowCount = 1_000
        let coordinator = tableView(for: tab, fontSize: 12.5).makeCoordinator()
        let table = MegaNSTableView()
        coordinator.tableView = table
        coordinator.syncColumns(force: true)
        let column = try #require(table.tableColumns.first)
        #expect(column.width == 64)

        column.width = 100
        coordinator.fitRowNumberColumn()
        #expect(column.width == 100)

        tab.totalRowCount = 93_000_000
        coordinator.fitRowNumberColumn()
        #expect(column.width >= neededWidth(row: 93_000_000, fontSize: 12.5))
    }

    private func tableView(for tab: WorkspaceTab, fontSize: Double) -> MegaTableView {
        MegaTableView(tab: tab, store: WorkspaceStore(), isEditable: false, showRowNumbers: true, alternatingRows: true,
                      monospaceCells: false, fontSize: fontSize, structuralRevision: 0, rowCountRevision: 0,
                      pageLoadRevision: 0, selectionRevision: 0, horizontalOverflow: .constant(HorizontalOverflowState()))
    }

    /// The width a row number cell needs to show `row` without cutting it off.
    private func neededWidth(row: Int, fontSize: Double) -> CGFloat {
        let cell = MegaCellView(isRowNumber: true)
        cell.label.font = .monospacedDigitSystemFont(ofSize: fontSize, weight: .regular)
        cell.label.stringValue = row.formatted()
        return cell.fittingSize.width
    }
}

@MainActor
final class MegaDBVisualAttachmentTests: XCTestCase {
    func testAttachOffscreenSnapshots() async throws {
        if let icnsURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: icnsURL) {
            NSApp.applicationIconImage = icon
        }
        let store = WorkspaceStore()
        await store.openSampleDataset()
        if let src = store.activeSource,
           let txTable = src.tables.first(where: { $0.name == "transactions" }) {
            await store.selectTable(source: src, table: txTable)
        }
        if let tab = store.activeTab {
            store.selectCell(rowIndex: 0, columnIndex: 9, rowIndexes: IndexSet(integer: 0), for: tab, syncToTable: true)
        }
        let macloving = Macloving(appSlug: "megadb")

        let specs: [(String, AnyView, CGSize, NSAppearance.Name)] = [
            ("main-light-1280.png", AnyView(MainWindowView(store: store)), CGSize(width: 1280, height: 800), .aqua),
            ("main-dark-1280.png", AnyView(MainWindowView(store: store)), CGSize(width: 1280, height: 800), .darkAqua),
            ("main-light-960.png", AnyView(MainWindowView(store: store)), CGSize(width: 960, height: 620), .aqua),
            ("settings-light.png", AnyView(SettingsWindowView(macloving: macloving)), CGSize(width: 720, height: 500), .aqua),
            ("settings-dark.png", AnyView(SettingsWindowView(macloving: macloving)), CGSize(width: 720, height: 500), .darkAqua),
            ("about-light.png", AnyView(MaclovingAboutView().background(Color(nsColor: .windowBackgroundColor))), CGSize(width: 360, height: 360), .aqua),
            ("about-dark.png", AnyView(MaclovingAboutView().background(Color(nsColor: .windowBackgroundColor))), CGSize(width: 360, height: 360), .darkAqua)
        ]

        for (name, view, size, appearance) in specs {
            let nsAppearance = NSAppearance(named: appearance)
            let hosting = NSHostingView(rootView: view
                .frame(width: size.width, height: size.height)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, appearance == .darkAqua ? .dark : .light)
            )
            hosting.appearance = nsAppearance
            hosting.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(
                contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.appearance = nsAppearance
            window.backgroundColor = .windowBackgroundColor
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(250))
            hosting.layoutSubtreeIfNeeded()

            let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        if let src = store.activeSource {
            store.closeSource(src)
        }
    }

    func testCaptureOnboardingSnapshotsForReview() throws {
        guard ProcessInfo.processInfo.environment["MEGADB_CAPTURE_ONBOARDING"] == "1" else {
            return
        }
        if let icnsURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: icnsURL) {
            NSApp.applicationIconImage = icon
        }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("megadb-onboarding-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let urls = try MaclovingOnboarding.writeSnapshots(to: dir, pages: MegaDBOnboarding.pages)
        XCTAssertEqual(urls.count, 6, "Expected 3 onboarding pages x 2 appearances")
        for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let data = try Data(contentsOf: url)
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
            attachment.name = url.lastPathComponent
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
