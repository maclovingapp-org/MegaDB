import Foundation

/// Capabilities exposed by an opened data source so the UI adapts controls cleanly.
public struct DataSourceCapabilities: Sendable, Hashable {
    public let supportsInlineEdit: Bool
    public let supportsRowInsertDelete: Bool
    public let supportsSQLConsole: Bool
    public let supportsRawSQLView: Bool
    public let supportsCSVOptions: Bool
    public let supportsDDLInspection: Bool

    public init(
        supportsInlineEdit: Bool = false,
        supportsRowInsertDelete: Bool = false,
        supportsSQLConsole: Bool = true,
        supportsRawSQLView: Bool = false,
        supportsCSVOptions: Bool = false,
        supportsDDLInspection: Bool = false
    ) {
        self.supportsInlineEdit = supportsInlineEdit
        self.supportsRowInsertDelete = supportsRowInsertDelete
        self.supportsSQLConsole = supportsSQLConsole
        self.supportsRawSQLView = supportsRawSQLView
        self.supportsCSVOptions = supportsCSVOptions
        self.supportsDDLInspection = supportsDDLInspection
    }
}

/// Unified, concurrency-safe facade over all MegaDB storage engines (50 GB CSV/TSV, JSON/JSONL, SQLite, DuckDB, Parquet, SQL dumps, XLSX).
public actor DataSourceSession {
    public let id: UUID
    public let url: URL
    public let format: DataSourceFormat
    public let fileSize: UInt64
    public let capabilities: DataSourceCapabilities

    private enum Backend {
        case csv(MegaCSVEngine)
        case json(JSONDataEngine)
        case sqlite(SQLiteEngine)
        case duckdb(DuckDBEngine)
        case parquet(DuckDBEngine, viewName: String)
        case sqlDump(SQLDumpEngine)
        case xlsx(XLSXEngine)
    }

    private let backend: Backend
    /// Lazy in-memory DuckDB instance for running analytical SQL over CSV/TSV/JSON/JSONL files.
    private var analyticalDuckDB: DuckDBEngine?

    public init(url: URL, format: DataSourceFormat? = nil, csvOptions: CSVParseOptions? = nil) async throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MegaDBError.fileNotFound(url)
        }
        self.id = UUID()
        self.url = url
        let resolvedFormat = format ?? DataSourceFormat.detect(url: url)
        self.format = resolvedFormat
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        self.fileSize = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0

        switch resolvedFormat {
        case .csv, .tsv:
            let engine = try MegaCSVEngine(url: url, options: csvOptions)
            self.backend = .csv(engine)
            self.capabilities = DataSourceCapabilities(
                supportsInlineEdit: true,
                supportsRowInsertDelete: true,
                supportsSQLConsole: true,
                supportsRawSQLView: false,
                supportsCSVOptions: true,
                supportsDDLInspection: false
            )
        case .json, .jsonl:
            let engine = try JSONDataEngine(url: url)
            self.backend = .json(engine)
            self.capabilities = DataSourceCapabilities(
                supportsInlineEdit: false,
                supportsRowInsertDelete: false,
                supportsSQLConsole: true,
                supportsRawSQLView: false,
                supportsCSVOptions: false,
                supportsDDLInspection: false
            )
        case .sqlite:
            let engine = try SQLiteEngine(url: url)
            let editable = !engine.isReadOnly
            self.backend = .sqlite(engine)
            self.capabilities = DataSourceCapabilities(
                supportsInlineEdit: editable,
                supportsRowInsertDelete: editable,
                supportsSQLConsole: true,
                supportsRawSQLView: false,
                supportsCSVOptions: false,
                supportsDDLInspection: true
            )
        case .duckdb:
            let engine = try DuckDBEngine(url: url)
            let editable = !engine.isReadOnly
            self.backend = .duckdb(engine)
            self.capabilities = DataSourceCapabilities(
                supportsInlineEdit: editable,
                supportsRowInsertDelete: editable,
                supportsSQLConsole: true,
                supportsRawSQLView: false,
                supportsCSVOptions: false,
                supportsDDLInspection: false
            )
        case .parquet:
            let engine = try DuckDBEngine(url: nil)
            let viewName = Self.sanitizedViewName(from: url)
            try await engine.registerFileView(viewName: viewName, fileURL: url, format: .parquet)
            self.backend = .parquet(engine, viewName: viewName)
            self.capabilities = DataSourceCapabilities(
                supportsInlineEdit: false,
                supportsRowInsertDelete: false,
                supportsSQLConsole: true,
                supportsRawSQLView: false,
                supportsCSVOptions: false,
                supportsDDLInspection: false
            )
        case .sqlDump:
            let engine = try SQLDumpEngine(sourceURL: url)
            self.backend = .sqlDump(engine)
            self.capabilities = DataSourceCapabilities(
                supportsInlineEdit: false,
                supportsRowInsertDelete: false,
                supportsSQLConsole: true,
                supportsRawSQLView: true,
                supportsCSVOptions: false,
                supportsDDLInspection: true
            )
        case .xlsx:
            let engine = try XLSXEngine(url: url)
            self.backend = .xlsx(engine)
            self.capabilities = DataSourceCapabilities(
                supportsInlineEdit: false,
                supportsRowInsertDelete: false,
                supportsSQLConsole: false,
                supportsRawSQLView: false,
                supportsCSVOptions: false,
                supportsDDLInspection: false
            )
        }
    }

    // MARK: - Background Indexing / Preparation

    public func prepareIndex(onProgress: @escaping @Sendable (IndexingProgress) -> Void) async throws {
        switch backend {
        case .csv(let engine):
            await engine.buildFullIndex(onProgress: onProgress)
        case .json(let engine):
            await engine.buildFullIndex(onProgress: onProgress)
        case .sqlDump(let engine):
            try await engine.parseAndImport(onProgress: onProgress)
        default:
            onProgress(IndexingProgress(indexedBytes: fileSize, totalBytes: fileSize, indexedRows: 0, isComplete: true))
        }
    }

    // MARK: - Tables & Columns

    public func listTables() async throws -> [TableReference] {
        switch backend {
        case .csv(let engine):
            let rows = await engine.indexedRowCount
            return [TableReference(schema: nil, name: url.deletingPathExtension().lastPathComponent, kind: .file, estimatedRowCount: rows)]
        case .json(let engine):
            let rows = await engine.indexedRowCount
            return [TableReference(schema: nil, name: url.deletingPathExtension().lastPathComponent, kind: .file, estimatedRowCount: rows)]
        case .sqlite(let engine):
            return try await engine.listTables()
        case .duckdb(let engine):
            return try await engine.listTables()
        case .parquet(_, let viewName):
            return [TableReference(schema: nil, name: viewName, kind: .file)]
        case .sqlDump(let engine):
            return try await engine.sqlite.listTables()
        case .xlsx(let engine):
            return await engine.listTables()
        }
    }

    public func columns(for table: TableReference) async throws -> [ColumnDescriptor] {
        switch backend {
        case .csv(let engine):
            return await engine.columns
        case .json(let engine):
            return await engine.columns
        case .sqlite(let engine):
            return try await engine.columns(for: table.name)
        case .duckdb(let engine):
            return try await engine.columns(for: DuckDBEngine.qualifiedName(schema: table.schema, table: table.name))
        case .parquet(let engine, let viewName):
            return try await engine.columns(for: DuckDBEngine.quoteIdentifier(viewName))
        case .sqlDump(let engine):
            return try await engine.sqlite.columns(for: table.name)
        case .xlsx(let engine):
            return await engine.sheet(named: table.name)?.columns ?? []
        }
    }

    public func tableDDL(for table: TableReference) async throws -> String? {
        switch backend {
        case .sqlite(let engine):
            return try await engine.tableDDL(for: table.name)
        case .sqlDump(let engine):
            return try await engine.sqlite.tableDDL(for: table.name)
        default:
            return nil
        }
    }

    // MARK: - CSV Options

    public func currentCSVOptions() async -> CSVParseOptions? {
        if case .csv(let engine) = backend {
            return await engine.options
        }
        return nil
    }

    public func updateCSVOptions(_ options: CSVParseOptions) async {
        if case .csv(let engine) = backend {
            await engine.updateOptions(options)
            analyticalDuckDB = nil
        }
    }

    // MARK: - Querying & Virtualized Row Access

    public func applyQuery(
        table: TableReference,
        columns: [ColumnDescriptor],
        query: TableQueryState,
        onProgress: (@Sendable (IndexingProgress) -> Void)? = nil
    ) async throws -> Int {
        switch backend {
        case .csv(let engine):
            let count = await engine.applyQuery(query, onProgress: onProgress)
            if await engine.isSortTooLarge { throw Self.sortTooLarge }
            return count
        case .json(let engine):
            let count = await engine.applyQuery(query)
            if await engine.isSortTooLarge { throw Self.sortTooLarge }
            return count
        case .sqlite(let engine):
            return try await engine.rowCount(for: table.name, columns: columns, query: query)
        case .duckdb(let engine):
            let qName = DuckDBEngine.qualifiedName(schema: table.schema, table: table.name)
            return try await engine.rowCount(for: qName, columns: columns, query: query)
        case .parquet(let engine, let viewName):
            return try await engine.rowCount(for: DuckDBEngine.quoteIdentifier(viewName), columns: columns, query: query)
        case .sqlDump(let engine):
            return try await engine.sqlite.rowCount(for: table.name, columns: columns, query: query)
        case .xlsx(let engine):
            return await engine.rowCount(sheetName: table.name, query: query)
        }
    }

    /// Instant O(1)/O(log N) row count estimate for immediate table open without blocking on full table scans.
    public func fastEstimatedRowCount(for table: TableReference, columns: [ColumnDescriptor], query: TableQueryState) async throws -> (count: Int, isExact: Bool) {
        if query.isFiltered || query.sort != nil {
            let exact = try await rowCount(for: table, columns: columns, query: query)
            return (exact, true)
        }
        switch backend {
        case .csv(let engine):
            let cnt = await engine.effectiveTotalRowCount
            let done = await engine.isFullyIndexed
            return (cnt, done)
        case .json(let engine):
            let cnt = await engine.effectiveTotalRowCount
            let done = await engine.isFullyIndexed
            return (cnt, done)
        case .sqlite(let engine):
            return try await engine.fastEstimatedRowCount(for: table.name)
        case .sqlDump(let engine):
            return try await engine.sqlite.fastEstimatedRowCount(for: table.name)
        case .duckdb(let engine):
            let qName = DuckDBEngine.qualifiedName(schema: table.schema, table: table.name)
            return (try await engine.rowCount(for: qName, columns: columns, query: query), true)
        case .parquet(let engine, let viewName):
            return (try await engine.rowCount(for: DuckDBEngine.quoteIdentifier(viewName), columns: columns, query: query), true)
        case .xlsx(let engine):
            return (await engine.rowCount(sheetName: table.name, query: query), true)
        }
    }

    public func rowCount(for table: TableReference, columns: [ColumnDescriptor], query: TableQueryState) async throws -> Int {
        switch backend {
        case .csv(let engine):
            return await engine.effectiveTotalRowCount
        case .json(let engine):
            return await engine.effectiveTotalRowCount
        case .sqlite(let engine):
            return try await engine.rowCount(for: table.name, columns: columns, query: query)
        case .duckdb(let engine):
            let qName = DuckDBEngine.qualifiedName(schema: table.schema, table: table.name)
            return try await engine.rowCount(for: qName, columns: columns, query: query)
        case .parquet(let engine, let viewName):
            return try await engine.rowCount(for: DuckDBEngine.quoteIdentifier(viewName), columns: columns, query: query)
        case .sqlDump(let engine):
            return try await engine.sqlite.rowCount(for: table.name, columns: columns, query: query)
        case .xlsx(let engine):
            return await engine.rowCount(sheetName: table.name, query: query)
        }
    }

    public func fetchRows(
        for table: TableReference,
        columns: [ColumnDescriptor],
        range: Range<Int>,
        query: TableQueryState
    ) async throws -> [TableRow] {
        guard !range.isEmpty else { return [] }
        switch backend {
        case .csv(let engine):
            return await engine.fetchRows(in: range)
        case .json(let engine):
            var rows: [TableRow] = []
            rows.reserveCapacity(range.count)
            for idx in range {
                if let r = await engine.fetchRow(at: idx) { rows.append(r) }
            }
            return rows
        case .sqlite(let engine):
            let hasRID: Bool = table.kind == .table ? await engine.hasRowID(for: table.name) : false
            return try await engine.fetchRows(for: table.name, columns: columns, range: range, query: query, includeRowID: hasRID)
        case .duckdb(let engine):
            let qName = DuckDBEngine.qualifiedName(schema: table.schema, table: table.name)
            let includeRowID = table.kind == .table
            do {
                return try await engine.fetchRows(for: qName, columns: columns, range: range, query: query, includeRowID: includeRowID)
            } catch {
                return try await engine.fetchRows(for: qName, columns: columns, range: range, query: query, includeRowID: false)
            }
        case .parquet(let engine, let viewName):
            return try await engine.fetchRows(for: DuckDBEngine.quoteIdentifier(viewName), columns: columns, range: range, query: query, includeRowID: false)
        case .sqlDump(let engine):
            return try await engine.sqlite.fetchRows(for: table.name, columns: columns, range: range, query: query, includeRowID: false)
        case .xlsx(let engine):
            return await engine.fetchRows(sheetName: table.name, query: query, range: range)
        }
    }

    private static let sortTooLarge = MegaDBError.unsupportedFormat(
        "sorting more than \(MegaCSVEngine.maxSortedRows.formatted()) rows. Filter the table first, or sort in the SQL console with ORDER BY and LIMIT."
    )

    // MARK: - Export

    /// Writes every row of the table, as searched, filtered and sorted, to a file.
    public func export(table: TableReference, columns: [ColumnDescriptor], query: TableQueryState, format: ExportFormat, to destination: URL) async throws {
        var batchSize = 2048
        var source: (duck: DuckDBEngine, name: String)?
        var sqlite: SQLiteEngine?
        switch backend {
        case .sqlite(let engine): sqlite = engine
        case .sqlDump(let engine): sqlite = engine.sqlite
        case .duckdb(let engine): source = (engine, DuckDBEngine.qualifiedName(schema: table.schema, table: table.name))
        case .parquet(let engine, let viewName): source = (engine, DuckDBEngine.quoteIdentifier(viewName))
        case .csv, .json:
            // Rows that aren't indexed yet would be missing.
            try await prepareIndex { _ in }
            try Task.checkCancellation()
        case .xlsx: break
        }

        if let sqlite {
            let stream = try await sqlite.makeRowStream(tableName: table.name, columns: columns, query: query)
            try await DataExporter.export(columns: columns, rowCount: Int.max, tableName: table.name, format: format, destinationURL: destination) { range in
                try stream.next(range.count)
            }
            return
        }
        if let source {
            if format == .parquet {
                try await DataExporter.replacing(destination) { url in
                    try await source.duck.exportToParquet(qualifiedSource: source.name, columns: columns, query: query, destinationURL: url)
                }
                return
            }
            // Each batch starts over from the first row, so fewer, larger ones.
            batchSize = 50_000
        }
        let total = try await rowCount(for: table, columns: columns, query: query)
        try await DataExporter.export(
            columns: columns, rowCount: total, tableName: table.name, format: format, destinationURL: destination, batchSize: batchSize
        ) { range in
            try await self.fetchRows(for: table, columns: columns, range: range, query: query)
        }
    }

    // MARK: - Inline Editing & Persistence

    public func updateCell(
        table: TableReference,
        column: ColumnDescriptor,
        row: TableRow,
        newValue: CellValue
    ) async throws {
        switch backend {
        case .csv(let engine):
            try await engine.setCellValue(newValue, recordID: row.recordID, columnIndex: column.index)
        case .sqlite(let engine):
            guard let rid = row.recordID else {
                throw MegaDBError.editFailed("This table or view does not expose an editable rowid.")
            }
            try await engine.updateCell(tableName: table.name, columnName: column.name, newValue: newValue, rowID: rid)
        case .duckdb(let engine):
            guard let rid = row.recordID else {
                throw MegaDBError.editFailed("This table or view does not expose an editable rowid.")
            }
            let qName = DuckDBEngine.qualifiedName(schema: table.schema, table: table.name)
            try await engine.updateCell(qualifiedTable: qName, columnName: column.name, newValue: newValue, rowID: rid)
        default:
            throw MegaDBError.readOnlySource("\(format.displayName) files are read-only. Export to CSV or Parquet to save changes.")
        }
    }

    public func insertRow(table: TableReference, columns: [ColumnDescriptor]) async throws {
        switch backend {
        case .csv(let engine):
            _ = await engine.appendEmptyRow()
        case .sqlite(let engine):
            try await engine.insertDefaultRow(tableName: table.name, columns: columns)
        default:
            throw MegaDBError.readOnlySource("Inserting rows is supported for CSV and SQLite tables.")
        }
    }

    public func deleteRow(table: TableReference, row: TableRow) async throws {
        switch backend {
        case .sqlite(let engine):
            guard let rid = row.recordID else { throw MegaDBError.editFailed("Row ID unavailable.") }
            try await engine.deleteRow(tableName: table.name, rowID: rid)
        case .duckdb(let engine):
            guard let rid = row.recordID else { throw MegaDBError.editFailed("Row ID unavailable.") }
            let qName = DuckDBEngine.qualifiedName(schema: table.schema, table: table.name)
            try await engine.deleteRow(qualifiedTable: qName, rowID: rid)
        default:
            throw MegaDBError.readOnlySource("Deleting rows is supported for SQLite and DuckDB tables.")
        }
    }

    public func pendingCSVEditCount() async -> Int {
        if case .csv(let engine) = backend {
            return await engine.pendingEditCount
        }
        return 0
    }

    public func savePendingCSVEdits(to destination: URL? = nil) async throws {
        guard case .csv(let engine) = backend else { return }
        try await engine.saveEdits(to: destination)
    }

    public func revertPendingCSVEdits() async {
        if case .csv(let engine) = backend {
            await engine.revertEdits()
        }
    }

    // MARK: - SQL Console Execution

    public func defaultSQLQuery(for table: TableReference) -> String {
        switch backend {
        case .csv, .json:
            return "SELECT *\nFROM data\nLIMIT 100;"
        case .parquet(_, let viewName):
            return "SELECT *\nFROM \(DuckDBEngine.quoteIdentifier(viewName))\nLIMIT 100;"
        case .duckdb:
            let q = DuckDBEngine.qualifiedName(schema: table.schema, table: table.name)
            return "SELECT *\nFROM \(q)\nLIMIT 100;"
        case .sqlite, .sqlDump:
            return "SELECT *\nFROM \(SQLiteEngine.quoteIdentifier(table.name))\nLIMIT 100;"
        case .xlsx:
            return "-- SQL querying is available for CSV, TSV, JSON, Parquet, SQLite, DuckDB, and SQL dumps."
        }
    }

    public func executeSQL(_ sql: String, maxRows: Int = 50_000) async throws -> SQLQueryResult {
        switch backend {
        case .sqlite(let engine):
            return try await engine.executeUserSQL(sql, maxRows: maxRows)
        case .sqlDump(let engine):
            return try await engine.sqlite.executeUserSQL(sql, maxRows: maxRows)
        case .duckdb(let engine):
            return try await engine.executeSQL(sql, maxRows: maxRows)
        case .parquet(let engine, _):
            return try await engine.executeSQL(sql, maxRows: maxRows)
        case .csv(let csvEngine):
            let duck = try await ensureAnalyticalDuckDB(csvOptions: await csvEngine.options)
            return try await duck.executeSQL(sql, maxRows: maxRows)
        case .json:
            let duck = try await ensureAnalyticalDuckDB(csvOptions: nil)
            return try await duck.executeSQL(sql, maxRows: maxRows)
        case .xlsx:
            throw MegaDBError.unsupportedFormat("SQL console is not available for Excel files directly.")
        }
    }

    private func ensureAnalyticalDuckDB(csvOptions: CSVParseOptions?) async throws -> DuckDBEngine {
        if let existing = analyticalDuckDB {
            return existing
        }
        let duck = try DuckDBEngine(url: nil)
        try await duck.registerFileView(viewName: "data", fileURL: url, format: format, csvOptions: csvOptions)
        let altName = Self.sanitizedViewName(from: url)
        if altName.lowercased() != "data" {
            try await duck.registerFileView(viewName: altName, fileURL: url, format: format, csvOptions: csvOptions)
        }
        analyticalDuckDB = duck
        return duck
    }

    // MARK: - Raw SQL Slice (for `.sql` dump Raw SQL Tab)

    public func readRawSQLSlice(byteOffset: UInt64, maxBytes: Int = 256 * 1024) async -> (text: String, nextOffset: UInt64, isEOF: Bool)? {
        guard case .sqlDump(let engine) = backend else { return nil }
        return await engine.readRawSQLSlice(byteOffset: byteOffset, maxBytes: maxBytes)
    }

    // MARK: - Column Statistics

    public func computeColumnStatistics(table: TableReference, column: ColumnDescriptor, exact: Bool = false) async throws -> ColumnStatistics {
        switch backend {
        case .csv(let engine):
            return await engine.computeColumnStatistics(columnIndex: column.index, maxSampleRows: exact ? 1_000_000 : 50_000)
        case .json(let engine):
            return await engine.computeColumnStatistics(columnIndex: column.index, maxSampleRows: exact ? 1_000_000 : 50_000)
        case .sqlite(let engine):
            return try await engine.computeColumnStatistics(tableName: table.name, columnName: column.name, exact: exact)
        case .duckdb(let engine):
            let q = DuckDBEngine.qualifiedName(schema: table.schema, table: table.name)
            return try await engine.computeColumnStatistics(qualifiedSource: q, columnName: column.name, exact: exact)
        case .parquet(let engine, let viewName):
            return try await engine.computeColumnStatistics(qualifiedSource: DuckDBEngine.quoteIdentifier(viewName), columnName: column.name, exact: exact)
        case .sqlDump(let engine):
            return try await engine.sqlite.computeColumnStatistics(tableName: table.name, columnName: column.name, exact: exact)
        case .xlsx(let engine):
            return await engine.computeColumnStatistics(sheetName: table.name, columnIndex: column.index)
        }
    }

    private static func sanitizedViewName(from url: URL) -> String {
        let stem = url.deletingPathExtension().lastPathComponent
        let cleaned = stem.map { ch -> Character in
            ch.isLetter || ch.isNumber || ch == "_" ? ch : "_"
        }
        let s = String(cleaned)
        if s.isEmpty || s.first?.isNumber == true {
            return "t_\(s)"
        }
        return s
    }
}
