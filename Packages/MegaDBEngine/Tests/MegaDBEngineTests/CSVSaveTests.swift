import Foundation
import Testing
@testable import MegaDBEngine

/// Saving an edited CSV must change the edited cells and nothing else.
@Suite("CSV saving keeps every row")
struct CSVSaveTests {
    private func file(_ text: String, encoding: String.Encoding = .utf8) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("megadb-save-\(UUID().uuidString).csv")
        try text.data(using: encoding)!.write(to: url)
        return url
    }
    private func text(_ url: URL) throws -> String { String(decoding: try Data(contentsOf: url), as: UTF8.self) }
    private func options(_ encoding: TextEncodingOption) -> CSVParseOptions {
        CSVParseOptions(delimiter: 44, quote: 34, hasHeaderRow: true, encoding: encoding)
    }

    private let fruit = "id,name\n1,apple\n2,pear\n3,apple pie\n4,fig\n"

    @Test func savingWhileSearchingKeepsTheOtherRows() async throws {
        let url = try file(fruit); defer { try? FileManager.default.removeItem(at: url) }
        let engine = try MegaCSVEngine(url: url)
        #expect(await engine.applyQuery(TableQueryState(searchText: "apple")) == 2)
        try await engine.setCellValue(.string("tart"), rowIndex: 1, columnIndex: 1)
        #expect(await engine.fetchRow(at: 1)?.values[1] == .string("tart"))
        try await engine.saveEdits()
        #expect(try text(url) == "id,name\n1,apple\n2,pear\n3,tart\n4,fig\n")
    }

    @Test func savingWhileSortedKeepsFileOrder() async throws {
        let url = try file(fruit); defer { try? FileManager.default.removeItem(at: url) }
        let engine = try MegaCSVEngine(url: url)
        _ = await engine.applyQuery(TableQueryState(sort: TableSort(columnIndex: 0, columnName: "id", ascending: false)))
        try await engine.setCellValue(.string("date"), rowIndex: 0, columnIndex: 1)
        try await engine.saveEdits()
        #expect(try text(url) == "id,name\n1,apple\n2,pear\n3,apple pie\n4,date\n")
    }

    @Test func anEditStaysWithItsRowWhenTheViewChanges() async throws {
        let url = try file(fruit); defer { try? FileManager.default.removeItem(at: url) }
        let engine = try MegaCSVEngine(url: url)
        try await engine.setCellValue(.string("plum"), rowIndex: 1, columnIndex: 1)
        _ = await engine.applyQuery(TableQueryState(searchText: "apple"))
        #expect(await engine.fetchRow(at: 1)?.values[1] == .string("apple pie"))
        try await engine.saveEdits()
        #expect(try text(url) == "id,name\n1,apple\n2,plum\n3,apple pie\n4,fig\n")
    }

    @Test func savingBeforeIndexingFinishesKeepsTheWholeFile() async throws {
        let rows = (0..<60_000).map { "\($0),row number \($0)" }
        let url = try file("id,name\n" + rows.joined(separator: "\n") + "\n"); defer { try? FileManager.default.removeItem(at: url) }
        let engine = try MegaCSVEngine(url: url)
        #expect(await engine.isFullyIndexed == false)
        try await engine.setCellValue(.string("edited"), rowIndex: 3, columnIndex: 1)
        try await engine.saveEdits()
        var expected = rows; expected[3] = "3,edited"
        #expect(try text(url) == "id,name\n" + expected.joined(separator: "\n") + "\n")
        await engine.buildFullIndex { _ in }
        #expect(await engine.effectiveTotalRowCount == 60_000)
    }

    @Test func untouchedBytesStayTheSame() async throws {
        // Byte order mark, CR LF, needless quotes, a multi-line cell, an uneven row and no final line ending.
        let source = "\u{FEFF}id,name\r\n1,\"a\"\r\n2,\"two\r\nlines\"\r\n3,c,extra,cells\r\n4,d"
        let url = try file(source); defer { try? FileManager.default.removeItem(at: url) }
        let engine = try MegaCSVEngine(url: url, options: options(.utf8))
        try await engine.setCellValue(.string("C, \"x\""), rowIndex: 2, columnIndex: 1)
        let added = await engine.appendEmptyRow()
        try await engine.setCellValue(.string("5"), rowIndex: added, columnIndex: 0)
        try await engine.setCellValue(.string("x\r\ny"), rowIndex: added, columnIndex: 1)
        try await engine.saveEdits()
        let start = "\u{FEFF}id,name\r\n1,\"a\"\r\n2,\"two\r\nlines\"\r\n3,\"C, \"\"x\"\"\",extra,cells\r\n4,d\r\n5,\"x\r\ny\""
        #expect(try Data(contentsOf: url).starts(with: Data(start.utf8)))
    }

    @Test func utf16FilesStayUTF16() async throws {
        let url = try file("id,name\n1,é\n2,b\n", encoding: .utf16LittleEndian); defer { try? FileManager.default.removeItem(at: url) }
        let engine = try MegaCSVEngine(url: url, options: options(.utf16LittleEndian))
        try await engine.setCellValue(.string("ß"), rowIndex: 1, columnIndex: 1)
        try await engine.saveEdits()
        #expect(String(data: try Data(contentsOf: url), encoding: .utf16LittleEndian) == "id,name\n1,é\n2,ß\n")
    }

    @Test func refusesToOverwriteAFileChangedElsewhere() async throws {
        let url = try file(fruit); defer { try? FileManager.default.removeItem(at: url) }
        let engine = try MegaCSVEngine(url: url)
        try await engine.setCellValue(.string("x"), rowIndex: 0, columnIndex: 1)
        try "id,name\n9,changed elsewhere\n".write(to: url, atomically: true, encoding: .utf8)
        await #expect(throws: MegaDBError.self) { try await engine.saveEdits() }
        #expect(try text(url) == "id,name\n9,changed elsewhere\n")
        #expect(await engine.pendingEditCount == 1)
    }

    @Test func charactersTheEncodingCannotStoreStopTheSave() async throws {
        let url = try file(fruit); defer { try? FileManager.default.removeItem(at: url) }
        let engine = try MegaCSVEngine(url: url, options: options(.isoLatin1))
        try await engine.setCellValue(.string("🍎"), rowIndex: 0, columnIndex: 1)
        await #expect(throws: MegaDBError.self) { try await engine.saveEdits() }
        #expect(try text(url) == fruit)
    }

    @Test func aRowFromBeforeASaveIsRefused() async throws {
        let url = try file(fruit); defer { try? FileManager.default.removeItem(at: url) }
        let engine = try MegaCSVEngine(url: url)
        let old = await engine.fetchRow(at: 3)
        try await engine.setCellValue(.string("a much longer name"), rowIndex: 0, columnIndex: 1)
        try await engine.saveEdits()
        await #expect(throws: MegaDBError.self) {
            try await engine.setCellValue(.string("x"), recordID: old?.recordID, columnIndex: 1)
        }
    }

    @Test func saveAsLeavesTheOriginalAlone() async throws {
        let url = try file(fruit); defer { try? FileManager.default.removeItem(at: url) }
        let copy = url.deletingPathExtension().appendingPathExtension("copy.csv"); defer { try? FileManager.default.removeItem(at: copy) }
        let engine = try MegaCSVEngine(url: url)
        _ = await engine.applyQuery(TableQueryState(searchText: "fig"))
        try await engine.setCellValue(.string("figs"), rowIndex: 0, columnIndex: 1)
        try await engine.saveEdits(to: copy)
        #expect(try text(url) == fruit)
        #expect(try text(copy) == fruit.replacingOccurrences(of: "fig", with: "figs"))
    }
}
