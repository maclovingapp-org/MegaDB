import Foundation
import Testing
@testable import MegaDBEngine

@Suite("MegaDBEngine Core Tests")
struct MegaDBEngineTests {

    @Test("CSV auto-detection identifies delimiter, header, and UTF-8 encoding")
    func testCSVAutoDetection() {
        let sample = """
        id;name;email;score
        1;Ada Lovelace;ada@example.com;99.5
        2;Grace Hopper;grace@example.com;100.0
        """
        let opts = CSVAutoDetector.detect(sampleData: Data(sample.utf8), fileExtension: "csv")
        #expect(opts.delimiter == UInt8(ascii: ";"))
        #expect(opts.hasHeaderRow == true)
        #expect(opts.encoding == .utf8)
    }

    @Test("CSV sparse checkpoint indexing scales across multi-checkpoint files with RFC 4180 quotes and embedded newlines")
    func testCSVLargeSparseCheckpointsAndQuotedNewlines() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("megadb-test-\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Write 5,000 rows (> 4 full 1,024-row checkpoints) including quoted commas, escaped quotes, and multiline values
        var text = "id,title,notes,amount\n"
        text.reserveCapacity(5_000 * 64)
        for i in 0..<5_000 {
            if i == 1500 {
                text += "\(i),\"Line 1\nLine 2\",\"Quoted \"\"hello\"\", world\",\(i * 10)\n"
            } else {
                text += "\(i),Item \(i),Simple note \(i),\(i).5\n"
            }
        }
        try Data(text.utf8).write(to: tmp)

        let engine = try MegaCSVEngine(url: tmp)
        await engine.buildFullIndex { _ in }

        let total = await engine.indexedRowCount
        #expect(total == 5_000)

        let cols = await engine.columns
        #expect(cols.map(\.name) == ["id", "title", "notes", "amount"])

        // Random access past checkpoint #1 (row 1500 with embedded newline)
        let row1500 = await engine.fetchRow(at: 1500)
        #expect(row1500?.values[0] == .string("1500"))
        #expect(row1500?.values[1] == .string("Line 1\nLine 2"))
        #expect(row1500?.values[2] == .string("Quoted \"hello\", world"))

        // Random access near end (row 4999)
        let lastRow = await engine.fetchRow(at: 4999)
        #expect(lastRow?.values[0] == .string("4999"))
        #expect(lastRow?.values[3] == .string("4999.5"))

        // Streaming search & filter
        let query = TableQueryState(
            searchText: "Quoted",
            filters: [FilterCondition(columnIndex: 0, columnName: "id", op: .equals, value: "1500")]
        )
        let matched = await engine.applyQuery(query)
        #expect(matched == 1)

        // Inline edit + atomic save
        _ = await engine.applyQuery(TableQueryState())
        try await engine.setCellValue(.string("Edited Title"), rowIndex: 10, columnIndex: 1)
        #expect(await engine.pendingEditCount == 1)
        try await engine.saveEdits()
        await engine.buildFullIndex { _ in }
        let reloadedRow10 = await engine.fetchRow(at: 10)
        #expect(reloadedRow10?.values[1] == .string("Edited Title"))
    }

    @Test("SQLite engine reads, filters, sorts, edits, and computes stats")
    func testSQLiteCRUDAndStats() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("megadb-test-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let engine = try SQLiteEngine.createNew(at: tmp)
        try await engine.executeScript("""
            CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT NOT NULL, age INTEGER);
            INSERT INTO users (name, age) VALUES ('Alice', 30), ('Bob', 25), ('Charlie', 40);
        """)

        let tables = try await engine.listTables()
        #expect(tables.map(\.name) == ["users"])

        let cols = try await engine.columns(for: "users")
        #expect(cols.count == 3)
        #expect(cols[0].isPrimaryKey == true)

        let sorted = try await engine.fetchRows(
            for: "users",
            columns: cols,
            range: 0..<3,
            query: TableQueryState(sort: TableSort(columnIndex: 2, columnName: "age", ascending: true)),
            includeRowID: true
        )
        #expect(sorted.map { $0.values[1].rawStringValue } == ["Bob", "Alice", "Charlie"])

        // Edit Bob's age inline
        let bobRowID = try #require(sorted[0].recordID)
        try await engine.updateCell(tableName: "users", columnName: "age", newValue: .integer(28), rowID: bobRowID)

        let stats = try await engine.computeColumnStatistics(tableName: "users", columnName: "age")
        #expect(stats.sampleSize == 3)
        #expect(stats.minValue == "28")
        #expect(stats.maxValue == "40")
    }

    @Test("SQL dump parser imports MySQL and PostgreSQL COPY statements into browsable tables")
    func testSQLDumpParsing() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("megadb-dump-\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let dump = """
        -- Sample mixed dump
        CREATE TABLE `products` (
          `id` INT NOT NULL AUTO_INCREMENT,
          `name` VARCHAR(100) NOT NULL,
          `price` DOUBLE,
          PRIMARY KEY (`id`),
          KEY `idx_name` (`name`)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

        INSERT INTO `products` (`id`, `name`, `price`) VALUES (1, 'Coffee', 4.5), (2, 'Tea\\'s Best', 3.25);

        CREATE TABLE public.events (
          id SERIAL PRIMARY KEY,
          label TEXT
        );

        COPY public.events (id, label) FROM stdin;
        10\tlaunch
        11\t\\N
        \\.
        """
        try Data(dump.utf8).write(to: tmp)

        let session = try await DataSourceSession(url: tmp)
        try await session.prepareIndex { _ in }
        let tables = try await session.listTables()
        let names = Set(tables.map(\.name))
        #expect(names.contains("products"))
        #expect(names.contains("events"))

        let prodRef = try #require(tables.first { $0.name == "products" })
        let prodCols = try await session.columns(for: prodRef)
        let prodRows = try await session.fetchRows(for: prodRef, columns: prodCols, range: 0..<10, query: TableQueryState())
        #expect(prodRows.count == 2)
        #expect(prodRows[1].values[1].rawStringValue == "Tea's Best")

        let evtRef = try #require(tables.first { $0.name == "events" })
        let evtCols = try await session.columns(for: evtRef)
        let evtRows = try await session.fetchRows(for: evtRef, columns: evtCols, range: 0..<10, query: TableQueryState())
        #expect(evtRows.count == 2)
        #expect(evtRows[1].values[1].isNull == true)

        let rawSlice = await session.readRawSQLSlice(byteOffset: 0, maxBytes: 1024)
        #expect(rawSlice?.text.contains("CREATE TABLE") == true)
    }

    @Test("JSONL engine parses records and supports SQL queries via DuckDB")
    func testJSONLAndDuckDBSQL() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("megadb-test-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let content = """
        {"id": 1, "city": "Tokyo", "pop": 14000000}
        {"id": 2, "city": "Dhaka", "pop": 22000000}
        {"id": 3, "city": "Paris", "pop": 2100000}
        """
        try Data(content.utf8).write(to: tmp)

        let session = try await DataSourceSession(url: tmp)
        try await session.prepareIndex { _ in }
        let tables = try await session.listTables()
        let ref = try #require(tables.first)
        let cols = try await session.columns(for: ref)
        #expect(cols.count == 3)

        let sqlRes = try await session.executeSQL("SELECT city, pop FROM data WHERE pop > 10000000 ORDER BY pop DESC")
        #expect(sqlRes.rows.count == 2)
        #expect(sqlRes.rows[0].values[0].rawStringValue == "Dhaka")
    }

    @Test("DuckDB engine writes and queries Parquet and exports cleanly")
    func testDuckDBAndParquetExport() async throws {
        let tmpCSV = FileManager.default.temporaryDirectory.appendingPathComponent("megadb-exp-\(UUID().uuidString).csv")
        let tmpParquet = FileManager.default.temporaryDirectory.appendingPathComponent("megadb-exp-\(UUID().uuidString).parquet")
        defer {
            try? FileManager.default.removeItem(at: tmpCSV)
            try? FileManager.default.removeItem(at: tmpParquet)
        }

        try Data("k,v\na,10\nb,20\nc,30\n".utf8).write(to: tmpCSV)
        let session = try await DataSourceSession(url: tmpCSV)
        try await session.prepareIndex { _ in }
        let table = try #require(try await session.listTables().first)
        let cols = try await session.columns(for: table)

        try await DataExporter.export(
            columns: cols,
            rowCount: 3,
            tableName: "items",
            format: .parquet,
            destinationURL: tmpParquet
        ) { range in
            try await session.fetchRows(for: table, columns: cols, range: range, query: TableQueryState())
        }

        let pqSession = try await DataSourceSession(url: tmpParquet)
        let pqTable = try #require(try await pqSession.listTables().first)
        let pqCols = try await pqSession.columns(for: pqTable)
        let pqCount = try await pqSession.rowCount(for: pqTable, columns: pqCols, query: TableQueryState())
        #expect(pqCount == 3)
    }

    @Test("SQLite 120K-row table uses O(log N) estimate, keyset deep jump, and concurrent off-actor queries")
    func testSQLiteLargeTableKeysetAndConcurrentStats() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("megadb-large-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let engine = try SQLiteEngine.createNew(at: tmp)
        // Generate 120,000 rows in < 0.2s using SQLite recursive CTE
        try await engine.executeScript("""
            CREATE TABLE metrics (id INTEGER PRIMARY KEY, region TEXT NOT NULL, score REAL NOT NULL);
            WITH RECURSIVE cnt(x) AS (
                SELECT 1
                UNION ALL
                SELECT x + 1 FROM cnt WHERE x < 120000
            )
            INSERT INTO metrics (id, region, score)
            SELECT x, CASE (x % 4) WHEN 0 THEN 'NA' WHEN 1 THEN 'EU' WHEN 2 THEN 'APAC' ELSE 'LATAM' END, (x * 1.5)
            FROM cnt;
        """)

        let cols = try await engine.columns(for: "metrics")

        // Instant O(log N) estimate
        let estStart = CFAbsoluteTimeGetCurrent()
        let est = try await engine.fastEstimatedRowCount(for: "metrics")
        let estElapsed = CFAbsoluteTimeGetCurrent() - estStart
        #expect(est.count == 120_000)
        #expect(est.isExact == false)
        #expect(estElapsed < 0.25)

        // Deep jump to row 100,000 via O(log N) keyset seek
        let jumpStart = CFAbsoluteTimeGetCurrent()
        let deepRows = try await engine.fetchRows(
            for: "metrics",
            columns: cols,
            range: 100_000..<100_050,
            query: TableQueryState(),
            includeRowID: true
        )
        let jumpElapsed = CFAbsoluteTimeGetCurrent() - jumpStart
        #expect(deepRows.count == 50)
        #expect(deepRows[0].values[0] == .integer(100_001))
        #expect(deepRows[49].values[0] == .integer(100_050))
        #expect(jumpElapsed < 0.25)

        // Sequential next page uses cached anchor
        let nextRows = try await engine.fetchRows(
            for: "metrics",
            columns: cols,
            range: 100_050..<100_100,
            query: TableQueryState(),
            includeRowID: true
        )
        #expect(nextRows.count == 50)
        #expect(nextRows[0].values[0] == .integer(100_051))

        // Concurrent off-actor count + stats + SQL console + browsing without contention/deadlock
        async let exactCount = engine.rowCount(for: "metrics", columns: cols, query: TableQueryState())
        async let stats = engine.computeColumnStatistics(tableName: "metrics", columnName: "region", exact: true)
        async let userSQL = engine.executeUserSQL("SELECT region, COUNT(*) AS cnt FROM metrics GROUP BY region ORDER BY region")
        async let browsePage = engine.fetchRows(for: "metrics", columns: cols, range: 0..<50, query: TableQueryState(), includeRowID: true)

        let (c, s, q, p) = try await (exactCount, stats, userSQL, browsePage)
        #expect(c == 120_000)
        #expect(s.distinctCount == 4)
        #expect(s.sampleSize == 120_000)
        #expect(s.isExact == true)
        #expect(q.rows.count == 4)
        #expect(p.count == 50)
    }

    @Test("CSV off-actor indexing and ASCII byte pre-filter stay fast and accurate across 20K rows")
    func testCSVOffActorIndexingAndFastFilter() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("megadb-20k-\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: tmp) }

        var csv = "id,code,note\n"
        csv.reserveCapacity(20_000 * 32)
        for i in 0..<20_000 {
            if i == 12_345 {
                csv += "\(i),SPECIAL-KEY,NeedleMatchValue\n"
            } else {
                csv += "\(i),ITEM-\(i),StandardPayload\n"
            }
        }
        try Data(csv.utf8).write(to: tmp)

        let engine = try MegaCSVEngine(url: tmp)
        // Run indexing and concurrent fetchRows together (must not deadlock or fail)
        async let indexRun: Void = engine.buildFullIndex { _ in }
        let earlyRow = await engine.fetchRow(at: 0)
        await indexRun

        #expect(earlyRow?.values[0] == .string("0"))
        #expect(await engine.indexedRowCount == 20_000)

        let matched = await engine.applyQuery(TableQueryState(searchText: "needlematch"))
        #expect(matched == 1)
        let rows = await engine.fetchRows(in: 0..<5)
        #expect(rows.count == 1)
        #expect(rows[0].values[0] == .string("12345"))
        #expect(rows[0].values[1] == .string("SPECIAL-KEY"))
    }

    @Test("SQL dump batched importer handles 2,500 inserts rapidly")
    func testSQLDumpBatchedImport() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("megadb-batch-\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: tmp) }

        var dump = "CREATE TABLE logs (id INTEGER PRIMARY KEY, msg TEXT);\n"
        dump.reserveCapacity(2_500 * 48)
        for i in 1...2_500 {
            dump += "INSERT INTO logs (id, msg) VALUES (\(i), 'Message \(i)');\n"
        }
        try Data(dump.utf8).write(to: tmp)

        let session = try await DataSourceSession(url: tmp)
        try await session.prepareIndex { _ in }
        let tables = try await session.listTables()
        let logs = try #require(tables.first { $0.name == "logs" })
        let cols = try await session.columns(for: logs)
        let count = try await session.rowCount(for: logs, columns: cols, query: TableQueryState())
        #expect(count == 2_500)
    }
}
