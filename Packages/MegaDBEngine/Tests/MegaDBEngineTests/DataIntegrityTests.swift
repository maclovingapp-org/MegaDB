import Foundation
import SQLite3
import Testing
@testable import MegaDBEngine

private func tempFile(_ name: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("megadb-integrity-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent(name)
}

private func write(_ text: String, _ name: String) throws -> URL {
    let url = try tempFile(name)
    try Data(text.utf8).write(to: url)
    return url
}

private func open(_ url: URL) async throws -> (DataSourceSession, TableReference, [ColumnDescriptor]) {
    let session = try await DataSourceSession(url: url)
    try await session.prepareIndex { _ in }
    let table = try #require(try await session.listTables().first)
    return (session, table, try await session.columns(for: table))
}

private func exportCSV(_ session: DataSourceSession, _ table: TableReference, _ columns: [ColumnDescriptor], rows: Int,
                       query: TableQueryState = TableQueryState()) async throws -> [[String]] {
    let out = try tempFile("out.csv")
    try await DataExporter.export(columns: columns, rowCount: rows, tableName: "t", format: .csv, destinationURL: out) { range in
        try await session.fetchRows(for: table, columns: columns, range: range, query: query)
    }
    return try String(contentsOf: out, encoding: .utf8).split(separator: "\n").dropFirst().map { $0.split(separator: ",", omittingEmptySubsequences: false).map(String.init) }
}

@Suite("CSV rows stay complete")
struct CSVIntegrityTests {
    @Test("Rows read before indexing finished are read again in full")
    func rowsSeenBeforeIndexing() async throws {
        let url = try write("id\n" + (0..<5_000).map { "\($0)\n" }.joined(), "a.csv")
        let engine = try MegaCSVEngine(url: url)
        _ = await engine.fetchRows(in: 0..<256)      // the first page, as the app shows it
        await engine.buildFullIndex { _ in }
        let ids = await engine.fetchRows(in: 0..<5_000).compactMap { Int($0.values[0].rawStringValue) }
        #expect(ids == Array(0..<5_000))
    }

    @Test("A quote inside a field is only a character", arguments: [",", "\t"])
    func inchMarks(delimiter: String) async throws {
        let rows = ["1\(delimiter)5\" pipe\(delimiter)a", "2\(delimiter)\"quoted \"\"x\"\"\nline\"\(delimiter)b", "3\(delimiter)6\" x 4\"\(delimiter)c", "4\(delimiter)\"\"\(delimiter)d"]
        let url = try write("id\(delimiter)size\(delimiter)n\n" + rows.joined(separator: "\n") + "\n", delimiter == "," ? "a.csv" : "a.tsv")
        let (session, table, columns) = try await open(url)
        let read = try await session.fetchRows(for: table, columns: columns, range: 0..<10, query: TableQueryState())
        #expect(read.map { $0.values[0].rawStringValue } == ["1", "2", "3", "4"])
        #expect(read.map { $0.values[1].rawStringValue } == ["5\" pipe", "quoted \"x\"\nline", "6\" x 4\"", ""])
        #expect(read.map { $0.values[2].rawStringValue } == ["a", "b", "c", "d"])
    }

    @Test("Very wide rows are all read")
    func wideRows() async throws {
        let wide = String(repeating: "w", count: 60_000)
        let huge = String(repeating: "h", count: 5_000_000)
        var text = "id,v\n"
        for i in 0..<1_200 { text += "\(i),\(i == 700 ? "\"\(huge)\n\(huge)\"" : wide)\n" }
        let (session, table, columns) = try await open(try write(text, "wide.csv"))
        let rows = try await session.fetchRows(for: table, columns: columns, range: 900..<1_200, query: TableQueryState())
        #expect(rows.first?.values[0].rawStringValue == "900")
        #expect(rows.count == 300)
        let query = TableQueryState(filters: [FilterCondition(columnIndex: 0, columnName: "id", op: .greaterOrEqual, value: "699")])
        #expect(try await session.applyQuery(table: table, columns: columns, query: query) == 501)
    }

    @Test("Numbers sort as numbers")
    func numericSort() async throws {
        let (session, table, columns) = try await open(try write("n\n1.5\n-10\n1.25\n\n-2\n30\nabc\n4\n", "n.csv"))
        let query = TableQueryState(sort: TableSort(columnIndex: 0, columnName: "n", ascending: true))
        let count = try await session.applyQuery(table: table, columns: columns, query: query)
        let rows = try await session.fetchRows(for: table, columns: columns, range: 0..<count, query: query)
        #expect(rows.map { $0.values[0].rawStringValue } == ["", "-10", "-2", "1.25", "1.5", "4", "30", "abc"])
    }
}

@Suite("Exports are complete and never harm a file")
struct ExportIntegrityTests {
    @Test("Exporting over the opened file keeps every row")
    func exportOverSource() async throws {
        let url = try write("id,v\n" + (0..<3_000).map { "\($0),x\n" }.joined(), "a.csv")
        let (session, table, columns) = try await open(url)
        try await DataExporter.export(columns: columns, rowCount: 3_000, tableName: "t", format: .csv, destinationURL: url) { range in
            try await session.fetchRows(for: table, columns: columns, range: range, query: TableQueryState())
        }
        #expect(try String(contentsOf: url, encoding: .utf8).split(separator: "\n").count == 3_001)
    }

    @Test("A failed export leaves the file it would replace", arguments: ExportFormat.allCases)
    func failedExport(format: ExportFormat) async throws {
        struct Failure: Error {}
        let url = try write("precious", "keep.\(format.fileExtension)")
        await #expect(throws: (any Error).self) {
            try await DataExporter.export(columns: [ColumnDescriptor(index: 0, name: "a")], rowCount: 5_000, tableName: "t", format: format, destinationURL: url) { range in
                if range.lowerBound > 0 { throw Failure() }
                return range.map { TableRow(rowIndex: $0, values: [.string("x")]) }
            }
        }
        #expect(try String(contentsOf: url, encoding: .utf8) == "precious")
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path).count == 1)
    }

    @Test("Exporting from a session writes every row, counted or not, indexed or not")
    func sessionExport() async throws {
        func lines(_ session: DataSourceSession, _ query: TableQueryState = TableQueryState()) async throws -> [String] {
            let table = try #require(try await session.listTables().first)
            let out = try tempFile("out.csv")
            try await session.export(table: table, columns: try await session.columns(for: table), query: query, format: .csv, to: out)
            return try String(contentsOf: out, encoding: .utf8).split(separator: "\n").dropFirst().map { String($0.split(separator: ",")[0]) }
        }
        let csv = try await DataSourceSession(url: try write("id,v\n" + (0..<9_000).map { "\($0),x\n" }.joined(), "a.csv"))
        #expect(try await lines(csv) == (0..<9_000).map(String.init))

        let sqlite = try SQLiteEngine.createNew(at: try tempFile("gaps.sqlite"))
        try await sqlite.executeScript("CREATE TABLE t (id INTEGER PRIMARY KEY); WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 70000) INSERT INTO t SELECT x * 3 FROM c;")
        #expect(try await lines(DataSourceSession(url: sqlite.url)) == (1...70_000).map { String($0 * 3) })

        let duckURL = try tempFile("d.duckdb")
        do {
            let duck = try DuckDBEngine(url: duckURL)
            _ = try await duck.executeSQL("CREATE TABLE t AS SELECT i, [i] AS list, DATE '2024-01-01' + i::INTEGER AS d FROM range(120000) r(i)")
        }
        let duck = try await DataSourceSession(url: duckURL)
        let sorted = TableQueryState(sort: TableSort(columnIndex: 0, columnName: "i", ascending: false))
        #expect(try await lines(duck, sorted) == (0..<120_000).reversed().map(String.init))
        let table = try #require(try await duck.listTables().first)
        let parquet = try tempFile("d.parquet")
        try await duck.export(table: table, columns: try await duck.columns(for: table), query: TableQueryState(), format: .parquet, to: parquet)
        let (session, view, columns) = try await open(parquet)
        #expect(columns.map(\.declaredType) == ["BIGINT", "BIGINT[]", "DATE"])
        #expect(try await session.rowCount(for: view, columns: columns, query: TableQueryState()) == 120_000)
    }

    @Test("Line breaks, repeated column names and leading zeros survive")
    func values() async throws {
        let columns = [ColumnDescriptor(index: 0, name: "a"), ColumnDescriptor(index: 1, name: "a"), ColumnDescriptor(index: 2, name: "zip")]
        let row = TableRow(rowIndex: 0, values: [.string("x\r\ny"), .string("2"), .string("00501")])
        let csv = try tempFile("a.csv")
        try await DataExporter.export(columns: columns, rowCount: 1, tableName: "t", format: .csv, destinationURL: csv) { _ in [row] }
        #expect(try Data(contentsOf: csv) == Data("a,a,zip\n\"x\r\ny\",2,00501\n".utf8))
        let json = try tempFile("a.json")
        try await DataExporter.export(columns: columns, rowCount: 1, tableName: "t", format: .json, destinationURL: json) { _ in [row] }
        let object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [[String: Any]])
        #expect(object[0].count == 3)
        let parquet = try tempFile("a.parquet")
        try await DataExporter.export(columns: columns, rowCount: 1, tableName: "t", format: .parquet, destinationURL: parquet) { _ in [row] }
        let (session, table, read) = try await open(parquet)
        let back = try await session.fetchRows(for: table, columns: read, range: 0..<1, query: TableQueryState())
        #expect(back[0].values.map(\.rawStringValue) == ["x\r\ny", "2", "00501"])
    }
}

@Suite("SQLite tables with gaps")
struct SQLiteIntegrityTests {
    /// 60,000 rows spread over rowids 1…240,000.
    func sparse() async throws -> SQLiteEngine {
        let engine = try SQLiteEngine.createNew(at: try tempFile("sparse.sqlite"))
        try await engine.executeScript("""
            CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER);
            WITH RECURSIVE c(x) AS (SELECT 0 UNION ALL SELECT x + 1 FROM c WHERE x < 59999)
            INSERT INTO t SELECT CASE WHEN x < 30000 THEN x + 1 ELSE x * 4 END, x FROM c;
        """)
        return engine
    }

    @Test("Deep rows are the right rows once the table is counted")
    func deepRows() async throws {
        let engine = try await sparse()
        let columns = try await engine.columns(for: "t")
        #expect(try await engine.rowCount(for: "t", columns: columns, query: TableQueryState()) == 60_000)
        for start in [0, 26_000, 40_000, 59_990] {
            let rows = try await engine.fetchRows(for: "t", columns: columns, range: start..<(start + 10), query: TableQueryState(), includeRowID: true)
            #expect(rows.map { $0.values[1] } == (start..<(start + 10)).map { .integer(Int64($0)) })
        }
        try await engine.deleteRow(tableName: "t", rowID: "5")
        try await engine.deleteRow(tableName: "t", rowID: String(30_000 * 4))
        let rows = try await engine.fetchRows(for: "t", columns: columns, range: 40_000..<40_010, query: TableQueryState(), includeRowID: true)
        #expect(rows.first?.values[1] == .integer(40_002))
    }

    @Test("Exporting a table with gaps writes each row once")
    func export() async throws {
        let engine = try await sparse()
        let (session, table, columns) = try await open(engine.url)
        let rows = try await exportCSV(session, table, columns, rows: 60_000)
        #expect(rows.map { Int($0[1]) } == (0..<60_000).map { $0 })
    }

    @Test("Row IDs at the limits of 64 bits don't crash")
    func extremeRowIDs() async throws {
        let engine = try SQLiteEngine.createNew(at: try tempFile("extreme.sqlite"))
        try await engine.executeScript("CREATE TABLE t (v); INSERT INTO t (rowid, v) VALUES (-9223372036854775808, 'a'), (0, 'b'), (9223372036854775807, 'c');")
        #expect(try await engine.fastEstimatedRowCount(for: "t").count >= 3)
        let columns = try await engine.columns(for: "t")
        let rows = try await engine.fetchRows(for: "t", columns: columns, range: 0..<3, query: TableQueryState(), includeRowID: true)
        #expect(rows.map { $0.values[0].rawStringValue } == ["a", "b", "c"])
        _ = try await engine.fetchRows(for: "t", columns: columns, range: 30_000..<30_003, query: TableQueryState(), includeRowID: true)
    }

    @Test("A column named _rowid_ doesn't send an edit to another row")
    func rowIDColumn() async throws {
        let engine = try SQLiteEngine.createNew(at: try tempFile("alias.sqlite"))
        try await engine.executeScript("CREATE TABLE t (\"_rowid_\" INTEGER, v TEXT); INSERT INTO t VALUES (7, 'first'), (7, 'second');")
        let columns = try await engine.columns(for: "t")
        let rows = try await engine.fetchRows(for: "t", columns: columns, range: 0..<2, query: TableQueryState(), includeRowID: true)
        let first = try #require(rows.first { $0.values[1].rawStringValue == "first" })
        try await engine.updateCell(tableName: "t", columnName: "v", newValue: .string("edited"), rowID: try #require(first.recordID))
        let after = try await engine.executeSQL("SELECT v FROM t ORDER BY rowid")
        #expect(after.rows.map { $0.values[0] } == [.string("edited"), .string("second")])
    }

    @Test("Editing a row that is gone is an error")
    func editGoneRow() async throws {
        let engine = try await sparse()
        await #expect(throws: (any Error).self) { try await engine.updateCell(tableName: "t", columnName: "n", newValue: .integer(1), rowID: "999999999") }
    }

    @Test("The console runs every statement")
    func everyStatement() async throws {
        let engine = try SQLiteEngine.createNew(at: try tempFile("multi.sqlite"))
        _ = try await engine.executeUserSQL("CREATE TABLE t (v TEXT); INSERT INTO t VALUES ('a;b'); INSERT INTO t VALUES ('c'); -- done")
        let result = try await engine.executeUserSQL("SELECT 1; SELECT v FROM t ORDER BY v;")
        #expect(result.rows.map { $0.values[0].rawStringValue } == ["a;b", "c"])
        _ = try await engine.executeUserSQL("WITH x AS (SELECT 'z' AS v) INSERT INTO t SELECT v FROM x")
        #expect(try await engine.executeUserSQL("SELECT count(*) FROM t").rows[0].values[0] == .integer(3))
    }

    @Test("Text with a zero byte is kept whole")
    func zeroByte() async throws {
        let engine = try SQLiteEngine.createNew(at: try tempFile("nul.sqlite"))
        try await engine.executeScript("CREATE TABLE t (v TEXT); INSERT INTO t VALUES ('x');")
        try await engine.updateCell(tableName: "t", columnName: "v", newValue: .string("a\0b"), rowID: "1")
        #expect(try await engine.executeSQL("SELECT v FROM t").rows[0].values[0] == .string("a\0b"))
    }
}

@Suite("JSON Lines")
struct JSONLinesIntegrityTests {
    @Test("Long lines, blank lines and a late page are all read")
    func pages() async throws {
        var text = ""
        for i in 0..<3_000 {
            text += "{\"id\":\(i),\"v\":\"\(String(repeating: "x", count: i % 7 == 0 ? 4_000 : 1_500))\"}\n"
            if i % 100 == 0 { text += "\n  \n" }
        }
        let (session, table, columns) = try await open(try write(text, "a.jsonl"))
        #expect(try await session.rowCount(for: table, columns: columns, query: TableQueryState()) == 3_000)
        let id = try #require(columns.first { $0.name == "id" }).index
        let start = CFAbsoluteTimeGetCurrent()
        let rows = try await session.fetchRows(for: table, columns: columns, range: 0..<3_000, query: TableQueryState())
        print("COST jsonl 3000 rows", CFAbsoluteTimeGetCurrent() - start)
        #expect(rows.map { $0.values[id] } == (0..<3_000).map { .integer(Int64($0)) })
        let query = TableQueryState(filters: [FilterCondition(columnIndex: id, columnName: "id", op: .greaterThan, value: "2989")])
        #expect(try await session.applyQuery(table: table, columns: columns, query: query) == 10)
    }
}

@Suite("SQL dumps")
struct SQLDumpIntegrityTests {
    func rows(_ dump: String, _ table: String) async throws -> [[String]] {
        let session = try await DataSourceSession(url: try write(dump, "d.sql"))
        try await session.prepareIndex { _ in }
        let ref = try #require(try await session.listTables().first { $0.name == table })
        let columns = try await session.columns(for: ref)
        return try await session.fetchRows(for: ref, columns: columns, range: 0..<20_000, query: TableQueryState()).map { $0.values.map(\.rawStringValue) }
    }

    @Test("One bad statement doesn't repeat the good ones before it")
    func noDuplicates() async throws {
        let read = try await rows("CREATE TABLE t (v TEXT);\nINSERT INTO t VALUES ('a');\nINSERT INTO t VALUES ('b');\nINSERT INTO missing VALUES (1);\nINSERT INTO t VALUES ('c;\nd');\n", "t")
        #expect(read == [["a"], ["b"], ["c;\nd"]])
    }

    @Test("MySQL escapes, and backticks and 'public.' inside text")
    func mysqlText() async throws {
        let read = try await rows(#"""
        -- MySQL dump 10.13
        /* a comment; with a semicolon */
        CREATE TABLE `t` (`v` varchar(99));
        INSERT INTO `t` VALUES ('C:\\'),('back`tick public.x'),('a\\nb'),('it\'s'),('line\nbreak'),('q''q'); INSERT INTO `t` VALUES ('same line');
        """#, "t")
        #expect(read.map { $0[0] } == [#"C:\"#, "back`tick public.x", #"a\nb"#, "it's", "line\nbreak", "q'q", "same line"])
    }

    @Test("Standard SQL keeps backslashes, and characters across read chunks survive")
    func standardText() async throws {
        let read = try await rows(#"CREATE TABLE t (v TEXT);"# + "\n" + #"INSERT INTO t VALUES ('C:\dir\');"# + "\nINSERT INTO t VALUES ('b');\n", "t")
        #expect(read == [[#"C:\dir\"#], ["b"]])
        // 3-byte characters over a 2 MB boundary.
        let filler = "x" + String(repeating: "語", count: 900_000)
        let big = try await rows("CREATE TABLE t (v TEXT);\nINSERT INTO t VALUES ('\(filler)');\n", "t")
        #expect(big[0][0] == filler)
    }

    @Test("COPY data is unescaped once")
    func copy() async throws {
        let read = try await rows("CREATE TABLE public.\"my table\" (a text, b text);\nCOPY public.\"my table\" (a, b) FROM stdin;\nC:\\\\temp\\tx\t\\N\n\\.\n", "my table")
        #expect(read == [["C:\\temp\tx", ""]])
    }

    @Test("A dump can't attach another database")
    func attach() async throws {
        let victim = try tempFile("victim.sqlite")
        let other = try SQLiteEngine.createNew(at: victim)
        try await other.executeScript("CREATE TABLE keep (v); INSERT INTO keep VALUES (1);")
        let read = try await rows("CREATE TABLE t (v TEXT); ATTACH '\(victim.path)' AS x; INSERT INTO x.keep VALUES (2);\nINSERT INTO t VALUES ('ok'); ATTACH '\(victim.path)' AS y; DELETE FROM y.keep;\n", "t")
        #expect(read == [["ok"]])
        #expect(try await other.executeSQL("SELECT count(*) FROM keep").rows[0].values[0] == .integer(1))
    }
}

@Suite("Hostile workbooks")
struct WorkbookTests {
    /// A stored (uncompressed) ZIP.
    func archive(_ files: [(String, Data)], claimedSize: UInt32? = nil) -> Data {
        var body = Data(), central = Data()
        func put(_ values: [UInt32], widths: [Int], into data: inout Data) {
            for (value, width) in zip(values, widths) { for i in 0..<width { data.append(UInt8(truncatingIfNeeded: value >> UInt32(8 * i))) } }
        }
        for (name, data) in files {
            let n = Data(name.utf8), size = UInt32(data.count), offset = UInt32(body.count)
            let length = UInt32(n.count)
            put([0x04034b50, 20, 0, 0, 0, 0, size, size, length, 0], widths: [4, 2, 2, 2, 4, 4, 4, 4, 2, 2], into: &body)
            body.append(n)
            body.append(data)
            put([0x02014b50, 20, 20, 0, 0, 0, 0, size, claimedSize ?? size, length, 0, 0, 0, 0, 0, offset],
                widths: [4, 2, 2, 2, 2, 4, 4, 4, 4, 2, 2, 2, 2, 2, 4, 4], into: &central)
            central.append(n)
        }
        let count = UInt32(files.count), start = UInt32(body.count)
        body.append(central)
        put([0x06054b50, 0, count, count, UInt32(central.count), start, 0], widths: [4, 4, 2, 2, 4, 4, 2], into: &body)
        return body
    }

    func sheet(_ rows: String, strings: String = "") throws -> URL {
        let url = try tempFile("b.xlsx")
        try archive([("xl/worksheets/sheet1.xml", Data("<worksheet><sheetData>\(rows)</sheetData></worksheet>".utf8)),
                 ("xl/sharedStrings.xml", Data("<sst>\(strings)</sst>".utf8))]).write(to: url)
        return url
    }

    @Test("Cell references far outside Excel's grid")
    func cellReferences() async throws {
        for ref in ["ZZZZZZ1", "ZZZZZZZZZZZZZZZZZZZZZZZZZZZZ1", ""] {
            let engine = try XLSXEngine(url: try sheet("<row><c r=\"A1\"><v>1</v></c><c r=\"\(ref)\"><v>2</v></c></row>"))
            #expect((await engine.sheets.first?.columns.count ?? 0) <= 16_384)
        }
    }

    @Test("One cell far to the right doesn't fill memory")
    func sparseRows() async throws {
        let rows = (1...40_000).map { "<row><c r=\"A\($0)\"><v>\($0)</v></c></row>" }.joined() + "<row><c r=\"XFD1\"><v>1</v></c></row>"
        let engine = try XLSXEngine(url: try sheet(rows))
        let columns = await engine.sheets[0].columns.count
        #expect(columns == 16_384)
        let page = await engine.fetchRows(sheetName: "Sheet 1", query: TableQueryState())
        #expect(page.count == 40_001)
    }

    @Test("Reading hints for Japanese aren't part of the text")
    func phonetic() async throws {
        let engine = try XLSXEngine(url: try sheet("<row><c r=\"A1\" t=\"s\"><v>0</v></c></row>", strings: "<si><t>東京</t><rPh sb=\"0\" eb=\"2\"><t>トウキョウ</t></rPh></si>"))
        #expect(await engine.sheets[0].rows[0][0] == .string("東京"))
    }
}

@Suite("DuckDB")
struct DuckDBIntegrityTests {
    @Test("Every type shows its value")
    func types() async throws {
        let engine = try DuckDBEngine(url: try tempFile("t.duckdb"))
        _ = try await engine.executeSQL("CREATE TYPE mood AS ENUM ('ok', 'sad')")
        _ = try await engine.executeSQL("""
            CREATE TABLE t AS SELECT DATE '2024-02-03' AS d, TIME '10:11:12' AS tm, TIMESTAMP '2024-02-03 10:11:12' AS ts,
            INTERVAL 3 DAY AS iv, [1, 2] AS li, {'a': 1} AS st, 'ok'::mood AS en, 12345678901234567890.12::DECIMAL(38,2) AS de,
            170141183460469231731687303715884105727::HUGEINT AS hu, NULL AS nu, 7 AS i
        """)
        let expected = ["2024-02-03", "10:11:12", "2024-02-03 10:11:12", "3 days", "[1, 2]", "{'a': 1}", "ok", "12345678901234567890.12",
                        "170141183460469231731687303715884105727", "", "7"]
        let columns = try await engine.columns(for: "t")
        let rows = try await engine.fetchRows(for: "t", columns: columns, range: 0..<1, query: TableQueryState(), includeRowID: true)
        #expect(rows[0].values.map(\.rawStringValue) == expected)
        let result = try await engine.executeSQL("SELECT * FROM t;  -- all")
        #expect(result.rows[0].values.map(\.rawStringValue) == expected)
        #expect(result.columns.map(\.name).first == "d")
    }

    @Test("A query with more rows than are shown counts them without keeping them")
    func largeResult() async throws {
        let engine = try DuckDBEngine()
        let result = try await engine.executeSQL("SELECT i, i AS i FROM range(3000000) r(i) ORDER BY i DESC", maxRows: 100)
        #expect(result.rows.count == 100 && result.totalRowCount == 3_000_000)
        #expect(result.rows[0].values == [.integer(2_999_999), .integer(2_999_999)])
        #expect(result.columns.map(\.name) == ["i", "i"])
    }

    @Test("A column named rowid doesn't send an edit to other rows")
    func rowIDColumn() async throws {
        let engine = try DuckDBEngine(url: try tempFile("r.duckdb"))
        _ = try await engine.executeSQL("CREATE TABLE t (rowid INTEGER, v VARCHAR)")
        _ = try await engine.executeSQL("INSERT INTO t VALUES (7, 'a'), (7, 'b')")
        let columns = try await engine.columns(for: "t")
        let rows = try await engine.fetchRows(for: "t", columns: columns, range: 0..<2, query: TableQueryState(), includeRowID: true)
        #expect(rows.map(\.recordID) == [nil, nil])
        #expect(rows.map { $0.values[1].rawStringValue } == ["a", "b"])
    }

    @Test("Pages of a sorted table don't repeat or miss rows")
    func sortedPages() async throws {
        let engine = try DuckDBEngine(url: try tempFile("s.duckdb"))
        _ = try await engine.executeSQL("CREATE TABLE t AS SELECT i, i % 3 AS k FROM range(200000) r(i)")
        let columns = try await engine.columns(for: "t")
        let query = TableQueryState(sort: TableSort(columnIndex: 1, columnName: "k", ascending: true))
        var seen = Set<String>()
        for start in stride(from: 0, to: 200_000, by: 20_000) {
            for row in try await engine.fetchRows(for: "t", columns: columns, range: start..<(start + 20_000), query: query, includeRowID: true) {
                seen.insert(row.values[0].rawStringValue)
            }
        }
        #expect(seen.count == 200_000)
    }

    @Test("Opening an untrusted database can't load extensions or reach the network")
    func untrusted() async throws {
        let engine = try DuckDBEngine(url: try tempFile("u.duckdb"))
        let settings = try await engine.executeSQL("SELECT name, value FROM duckdb_settings() WHERE name IN ('autoinstall_known_extensions', 'autoload_known_extensions', 'allow_unsigned_extensions') ORDER BY name")
        #expect(settings.rows.map { $0.values[1].rawStringValue } == ["false", "false", "false"])
        await #expect(throws: (any Error).self) { try await engine.executeSQL("SELECT * FROM read_csv('https://example.invalid/a.csv')") }
    }
}
