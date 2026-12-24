import Foundation
import os
import SQLite3

/// Thread-safe handle box that lets Swift task cancellation immediately interrupt a long-running
/// `sqlite3_step` (`COUNT(*)`, `Stats`, `SQL Console`) without risking use-after-close.
private final class SQLiteInterruptBox: Sendable {
    private let state = OSAllocatedUnfairLock<UInt?>(initialState: nil)

    func attach(_ db: OpaquePointer) {
        let bits = UInt(bitPattern: db)
        state.withLock { $0 = bits }
    }

    func detach() {
        state.withLock { $0 = nil }
    }

    func interrupt() {
        state.withLock { bits in
            if let bits, let ptr = OpaquePointer(bitPattern: bits) {
                sqlite3_interrupt(ptr)
            }
        }
    }
}

/// Native `libsqlite3` engine engineered for multi-gigabyte SQLite databases:
/// - O(log N) instant row count estimation (`MAX(_rowid_)`) so opening 50M-row tables takes < 5 ms
/// - O(log N) keyset `WHERE _rowid_ >= ?` pagination (eliminates O(N) `OFFSET` hangs when scrolling deep!)
/// - Separate read-only connections for background exact counts, stats, and SQL Console so table scrolling never freezes
/// - 256 MB memory-mapped I/O (`PRAGMA mmap_size`) & 64 MB page cache
public actor SQLiteEngine {
    public let url: URL
    public let isReadOnly: Bool
    private let deleteFileOnClose: Bool
    private nonisolated(unsafe) var db: OpaquePointer?

    /// Cached per-table rowid metadata for instant O(log N) keyset pagination.
    private struct TableKeysetMeta {
        /// The name that reaches the real rowid: `_rowid_`, or another alias when a column has taken that one.
        let rowIDName: String?
        let minRowID: Int64?
        let maxRowID: Int64?
        /// Known `(rowIndex -> rowid)` anchors discovered during scrolling.
        var pageStartRowIDs: [Int: Int64] = [:]
        /// Every `anchorStride`th row of the counted table, in order. Until it is there, deep jumps are estimates.
        var anchors: [RowAnchor]?

        var hasRowID: Bool { rowIDName != nil }

        /// Rows after `rowID` moved by one because it was deleted (-1) or inserted (+1).
        mutating func shift(after rowID: Int64, by delta: Int) {
            pageStartRowIDs.removeAll()
            anchors = anchors?.compactMap { a in
                if a.rowID == rowID { return delta < 0 ? nil : a }
                return a.rowID > rowID ? RowAnchor(index: a.index + delta, rowID: a.rowID) : a
            }
        }
    }

    private struct RowAnchor: Sendable {
        var index: Int
        var rowID: Int64
    }

    private static let anchorStride = 4096
    /// SQLite's counter of changes made by other connections, when the cached metadata was read.
    private var dataVersion: Int64?
    /// Counts this engine's own changes, so a count that was running meanwhile isn't trusted for positions.
    private var writes = 0

    private var keysetCache: [String: TableKeysetMeta] = [:]

    public init(url: URL, readOnly: Bool = false, deleteFileOnClose: Bool = false) throws {
        self.url = url
        self.deleteFileOnClose = deleteFileOnClose
        var handle: OpaquePointer?
        let flags = readOnly
            ? (SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX)
            : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX)
        var rc = sqlite3_open_v2(url.path, &handle, flags, nil)
        var openedReadOnly = readOnly

        if rc != SQLITE_OK && !readOnly {
            if let h = handle { sqlite3_close(h); handle = nil }
            rc = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
            openedReadOnly = true
        }

        guard rc == SQLITE_OK, let validHandle = handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Error code \(rc)"
            if let h = handle { sqlite3_close(h) }
            throw MegaDBError.sqliteError(msg)
        }
        self.db = validHandle
        self.isReadOnly = openedReadOnly
        Self.configureReadOptimizations(validHandle)
    }

    public static func createNew(at url: URL, deleteFileOnClose: Bool = false) throws -> SQLiteEngine {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(url.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let validHandle = handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Error code \(rc)"
            if let h = handle { sqlite3_close(h) }
            throw MegaDBError.sqliteError(msg)
        }
        sqlite3_close(validHandle)
        return try SQLiteEngine(url: url, readOnly: false, deleteFileOnClose: deleteFileOnClose)
    }

    deinit {
        if let db { sqlite3_close(db) }
        if deleteFileOnClose { try? FileManager.default.removeItem(at: url) }
    }

    private static func configureReadOptimizations(_ handle: OpaquePointer) {
        sqlite3_busy_timeout(handle, 3000)
        // trusted_schema: views and triggers inside an opened file may not call functions with side effects.
        sqlite3_exec(handle, "PRAGMA mmap_size = 268435456; PRAGMA cache_size = -65536; PRAGMA temp_store = MEMORY; PRAGMA trusted_schema = OFF;", nil, nil, nil)
    }

    /// Opens an independent read-only connection for off-actor background queries (exact counts, stats, SQL console).
    private static func openReadOnlyConnection(path: String) throws -> OpaquePointer {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
        guard rc == SQLITE_OK, let valid = handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Error \(rc)"
            if let h = handle { sqlite3_close(h) }
            throw MegaDBError.sqliteError(msg)
        }
        configureReadOptimizations(valid)
        return valid
    }

    // MARK: - Schema Introspection

    public func listTables() throws -> [TableReference] {
        let sql = """
        SELECT name, type FROM sqlite_master
        WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite_%'
        ORDER BY CASE type WHEN 'table' THEN 0 ELSE 1 END, name COLLATE NOCASE
        """
        let result = try executeSQL(sql, maxRows: 5000)
        return result.rows.compactMap { row in
            guard row.values.count >= 2 else { return nil }
            let name = row.values[0].rawStringValue
            let kind: TableObjectKind = row.values[1].rawStringValue == "view" ? .view : .table
            return TableReference(schema: "main", name: name, kind: kind)
        }
    }

    public func tableDDL(for tableName: String) throws -> String? {
        guard let db else { throw MegaDBError.sqliteError("Database closed") }
        let sql = "SELECT sql FROM sqlite_master WHERE name = ? LIMIT 1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MegaDBError.sqliteError(Self.errorMessage(for: db))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (tableName as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        if sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) {
            return String(cString: cStr)
        }
        return nil
    }

    public func columns(for tableName: String) throws -> [ColumnDescriptor] {
        let quoted = Self.quoteIdentifier(tableName)
        let result = try executeSQL("PRAGMA table_info(\(quoted))", maxRows: 2048)
        return result.rows.enumerated().map { idx, row in
            let name = row.values.count > 1 ? row.values[1].rawStringValue : "Column \(idx + 1)"
            let decl = row.values.count > 2 ? row.values[2].rawStringValue : ""
            let notNull = row.values.count > 3 ? (row.values[3].rawStringValue == "1") : false
            let pk = row.values.count > 5 ? (row.values[5].rawStringValue != "0") : false
            return ColumnDescriptor(
                index: idx, name: name, declaredType: decl,
                inferredType: Self.mapDeclaredType(decl),
                isPrimaryKey: pk, isNullable: !notNull
            )
        }
    }

    public func hasRowID(for tableName: String) -> Bool {
        ensureKeysetMeta(for: tableName).hasRowID
    }

    /// The rowid alias no column of the table uses, or nil for views and WITHOUT ROWID tables.
    private static func rowIDName(for tableName: String, on db: OpaquePointer) -> String? {
        let q = quoteIdentifier(tableName)
        guard let info = try? executePrepared(on: db, sql: "PRAGMA table_xinfo(\(q))", bindings: [], maxRows: 4096) else { return nil }
        let taken = Set(info.rows.compactMap { $0.values.count > 1 ? $0.values[1].rawStringValue.lowercased() : nil })
        guard let name = ["_rowid_", "rowid", "oid"].first(where: { !taken.contains($0) }) else { return nil }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        return sqlite3_prepare_v2(db, "SELECT \(name) FROM \(q) LIMIT 0", -1, &stmt, nil) == SQLITE_OK ? name : nil
    }

    private func ensureKeysetMeta(for tableName: String) -> TableKeysetMeta {
        if let cached = keysetCache[tableName] { return cached }
        guard let db, let rowID = Self.rowIDName(for: tableName, on: db) else {
            let meta = TableKeysetMeta(rowIDName: nil, minRowID: nil, maxRowID: nil)
            if db != nil { keysetCache[tableName] = meta }
            return meta
        }
        // Two lookups: SQLite reads MIN and MAX together by scanning the whole table.
        let q = Self.quoteIdentifier(tableName)
        func edge(_ function: String) -> Int64? {
            guard let row = try? Self.executePrepared(on: db, sql: "SELECT \(function)(\(rowID)) FROM \(q)", bindings: [], maxRows: 1).rows.first,
                  case .integer(let id)? = row.values.first else { return nil }
            return id
        }
        let meta = TableKeysetMeta(rowIDName: rowID, minRowID: edge("MIN"), maxRowID: edge("MAX"))
        keysetCache[tableName] = meta
        return meta
    }

    /// Forgets row positions when another connection or app has changed the file.
    private func dropStaleMetadata() {
        guard let db, let row = try? Self.executePrepared(on: db, sql: "PRAGMA data_version", bindings: [], maxRows: 1).rows.first,
              case .integer(let version)? = row.values.first else { return }
        if let dataVersion, dataVersion != version { keysetCache.removeAll() }
        dataVersion = version
    }

    /// Rowids can span more than an Int64 holds.
    private static func span(_ minID: Int64, _ maxID: Int64) -> Int {
        let (difference, overflow) = maxID.subtractingReportingOverflow(minID)
        return overflow || difference == Int64.max ? Int.max : max(0, Int(difference) + 1)
    }

    // MARK: - Instant Estimated Row Count & Off-Actor Exact Count

    /// O(log N) row estimate (< 0.1 ms even on 50 GB SQLite tables!).
    /// Returns `(count, isExact)`. For small tables (< 50,000 rows), computes exact immediately.
    public func fastEstimatedRowCount(for tableName: String) throws -> (count: Int, isExact: Bool) {
        let meta = ensureKeysetMeta(for: tableName)
        if meta.hasRowID {
            guard let minID = meta.minRowID, let maxID = meta.maxRowID else {
                return (0, true)
            }
            let span = Self.span(minID, maxID)
            if span <= 50_000 {
                let exact = try rowCountSync(for: tableName, columns: [], query: TableQueryState())
                return (exact, true)
            }
            // Check sqlite_stat1 if ANALYZE was run on the DB
            if let statCount = queryStat1RowCount(for: tableName) {
                return (statCount, false)
            }
            // Nobody has more rows than this; a few extreme rowids would claim it.
            return (min(span, 1_000_000_000_000), false)
        }
        // Views or WITHOUT ROWID tables: check if <= 5000 rows quickly
        let probe = try executeSQL("SELECT COUNT(*) FROM (SELECT 1 FROM \(Self.quoteIdentifier(tableName)) LIMIT 5001)", maxRows: 1)
        if let first = probe.rows.first?.values.first, case .integer(let n) = first, n <= 5000 {
            return (Int(n), true)
        }
        return (5001, false)
    }

    private func queryStat1RowCount(for tableName: String) -> Int? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT stat FROM sqlite_stat1 WHERE tbl = ? LIMIT 1", -1, &stmt, nil) == SQLITE_OK else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (tableName as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        if sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) {
            let s = String(cString: cStr)
            if let firstToken = s.split(separator: " ").first, let n = Int(firstToken) {
                return n
            }
        }
        return nil
    }

    /// Runs exact `SELECT COUNT(*)` OFF-ACTOR on a separate read-only connection so browsing NEVER freezes!
    public func rowCount(for tableName: String, columns: [ColumnDescriptor], query: TableQueryState) async throws -> Int {
        let dbPath = self.url.path
        let quoted = Self.quoteIdentifier(tableName)
        let (whereClause, bindings) = Self.buildWhereClause(columns: columns, query: query)
        let sql = "SELECT COUNT(*) FROM \(quoted)\(whereClause)"
        let interruptBox = SQLiteInterruptBox()
        dropStaleMetadata()
        let meta = whereClause.isEmpty ? ensureKeysetMeta(for: tableName) : nil
        let version = dataVersion, writesBefore = writes

        let task = Task.detached(priority: .utility) { () throws -> (Int, [RowAnchor]?) in
            let ro = try Self.openReadOnlyConnection(path: dbPath)
            interruptBox.attach(ro)
            defer {
                interruptBox.detach()
                sqlite3_close(ro)
            }
            let res = try Self.executePrepared(on: ro, sql: sql, bindings: bindings, maxRows: 1)
            guard let first = res.rows.first?.values.first, case .integer(let n) = first else { return (0, nil) }
            let count = Int(n)
            guard let rowID = meta?.rowIDName, let minID = meta?.minRowID, let maxID = meta?.maxRowID else { return (count, nil) }
            return (count, try Self.anchors(on: ro, table: quoted, rowID: rowID, count: count, minID: minID, maxID: maxID))
        }

        let (count, anchors) = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            interruptBox.interrupt()
            task.cancel()
        }
        // Only if nothing changed the table while it was being counted.
        if let anchors, let meta, version == dataVersion, var current = keysetCache[tableName],
           current.anchors == nil, current.minRowID == meta.minRowID, current.maxRowID == meta.maxRowID, writes == writesBefore {
            current.anchors = anchors
            keysetCache[tableName] = current
        }
        return count
    }

    /// Where every `anchorStride`th row is. Without gaps the rowids follow from the first one; with gaps the table's
    /// rowids are read once, in the background.
    private static func anchors(on db: OpaquePointer, table: String, rowID: String, count: Int, minID: Int64, maxID: Int64) throws -> [RowAnchor] {
        if span(minID, maxID) == count {
            return stride(from: 0, to: count, by: anchorStride).map { RowAnchor(index: $0, rowID: minID + Int64($0)) }
        }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT \(rowID) FROM \(table) ORDER BY \(rowID)", -1, &stmt, nil) == SQLITE_OK else {
            throw MegaDBError.sqliteError(errorMessage(for: db))
        }
        var result: [RowAnchor] = []
        var index = 0
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW:
                if index % anchorStride == 0 {
                    if Task.isCancelled { throw MegaDBError.cancelled }
                    result.append(RowAnchor(index: index, rowID: sqlite3_column_int64(stmt, 0)))
                }
                index += 1
            case SQLITE_DONE: return result
            case SQLITE_INTERRUPT: throw MegaDBError.cancelled
            default: throw MegaDBError.sqliteError(errorMessage(for: db))
            }
        }
    }

    private func rowCountSync(for tableName: String, columns: [ColumnDescriptor], query: TableQueryState) throws -> Int {
        guard let db else { throw MegaDBError.sqliteError("Database closed") }
        let quoted = Self.quoteIdentifier(tableName)
        let (whereClause, bindings) = Self.buildWhereClause(columns: columns, query: query)
        let sql = "SELECT COUNT(*) FROM \(quoted)\(whereClause)"
        let res = try Self.executePrepared(on: db, sql: sql, bindings: bindings, maxRows: 1)
        if let first = res.rows.first?.values.first, case .integer(let n) = first {
            return Int(n)
        }
        return 0
    }

    // MARK: - O(log N) Keyset Paginated Browsing

    public func fetchRows(
        for tableName: String,
        columns: [ColumnDescriptor],
        range: Range<Int>,
        query: TableQueryState,
        includeRowID: Bool
    ) throws -> [TableRow] {
        guard !range.isEmpty, let db else { return [] }
        let quoted = Self.quoteIdentifier(tableName)
        let (whereClause, bindings) = Self.buildWhereClause(columns: columns, query: query)

        dropStaleMetadata()
        let meta = includeRowID ? ensureKeysetMeta(for: tableName) : nil
        let rowID = meta?.rowIDName

        // FAST PATH: Unfiltered, unsorted table with `_rowid_` -> O(log N) keyset seek!
        // Eliminates catastrophic O(N) `OFFSET 10000000` full-table walks on multi-GB SQLite databases.
        if whereClause.isEmpty && query.sort == nil, var meta, let rowID {
            guard let minID = meta.minRowID else { return [] }
            let startRow = range.lowerBound
            let count = range.count
            let from: Int64
            var skip = 0

            if let anchors = meta.anchors {
                // Exact: the nearest counted row before this one, then at most a few thousand steps.
                var low = 0, high = anchors.count
                while low < high {
                    let mid = (low + high) / 2
                    if anchors[mid].index <= startRow { low = mid + 1 } else { high = mid }
                }
                let anchor = low > 0 ? anchors[low - 1] : RowAnchor(index: 0, rowID: Int64.min)
                from = anchor.rowID
                skip = startRow - anchor.index
            } else if let exactAnchor = meta.pageStartRowIDs[startRow] {
                from = exactAnchor
            } else if startRow < 25_000 {
                // For near-start offsets, SQLite OFFSET is < 3 ms and handles sparse deleted rowids accurately
                from = Int64.min
                skip = startRow
            } else {
                // Deep jump before the table is counted: interpolate the rowid for an instant O(log N) seek.
                let (estimate, overflow) = minID.addingReportingOverflow(Int64(startRow))
                from = overflow ? Int64.max : estimate
            }

            let sql = "SELECT \(rowID) AS __megadb_rowid__, * FROM \(quoted) WHERE \(rowID) >= ? ORDER BY \(rowID) ASC LIMIT \(count) OFFSET \(skip)"
            let rows = try Self.executePrepared(on: db, sql: sql, bindings: [.integer(from)], maxRows: count).rows
                .enumerated().map { offset, row in
                    TableRow(rowIndex: startRow + offset, recordID: row.values.first?.rawStringValue, values: Array(row.values.dropFirst()))
                }

            // Record next-page anchor for instant sequential scrolling even with rowid gaps!
            if meta.anchors == nil, rows.count == count, let last = rows.last?.recordID.flatMap(Int64.init), last < Int64.max {
                if meta.pageStartRowIDs.count > 2048 { meta.pageStartRowIDs.removeAll(keepingCapacity: true) }
                meta.pageStartRowIDs[startRow + count] = last + 1
                keysetCache[tableName] = meta
            }
            return rows
        }

        // Standard SQL path (filtered, sorted, or views / WITHOUT ROWID tables)
        var orderClause = ""
        if let sort = query.sort {
            orderClause = " ORDER BY \(Self.quoteIdentifier(sort.columnName)) \(sort.ascending ? "ASC" : "DESC")"
        }

        let selectCols = rowID.map { "\($0) AS __megadb_rowid__, *" } ?? "*"
        let sql = "SELECT \(selectCols) FROM \(quoted)\(whereClause)\(orderClause) LIMIT \(range.count) OFFSET \(range.lowerBound)"
        let res = try Self.executePrepared(on: db, sql: sql, bindings: bindings, maxRows: range.count)

        return res.rows.enumerated().map { offset, row in
            if rowID != nil && !row.values.isEmpty {
                let rid = row.values[0].rawStringValue
                return TableRow(rowIndex: range.lowerBound + offset, recordID: rid, values: Array(row.values.dropFirst()))
            } else {
                return TableRow(rowIndex: range.lowerBound + offset, recordID: nil, values: row.values)
            }
        }
    }

    // MARK: - Inline Editing (UPDATE / INSERT / DELETE)

    public func updateCell(tableName: String, columnName: String, newValue: CellValue, rowID: String) throws {
        guard !isReadOnly, let db else { throw MegaDBError.readOnlySource("SQLite database is opened read-only.") }
        guard let alias = ensureKeysetMeta(for: tableName).rowIDName else { throw MegaDBError.editFailed("This table has no row IDs.") }
        let sql = "UPDATE \(Self.quoteIdentifier(tableName)) SET \(Self.quoteIdentifier(columnName)) = ? WHERE \(alias) = ?"
        let result = try Self.executePrepared(on: db, sql: sql, bindings: [newValue, .string(rowID)], maxRows: 0)
        // Changing an INTEGER PRIMARY KEY moves the row.
        if ensureKeysetMeta(for: tableName).rowIDName != nil, try columns(for: tableName).contains(where: { $0.name == columnName && $0.isPrimaryKey }) {
            keysetCache.removeValue(forKey: tableName)
        }
        writes += 1
        guard result.affectedRows != 0 else { throw MegaDBError.editFailed("The row is no longer in the table.") }
    }

    public func insertDefaultRow(tableName: String, columns: [ColumnDescriptor]) throws {
        guard !isReadOnly, let db else { throw MegaDBError.readOnlySource("SQLite database is opened read-only.") }
        defer { rowInserted(into: tableName) }
        do {
            _ = try Self.executePrepared(on: db, sql: "INSERT INTO \(Self.quoteIdentifier(tableName)) DEFAULT VALUES", bindings: [], maxRows: 0)
        } catch {
            let nonPK = columns.filter { !$0.isPrimaryKey }
            let targetCols = nonPK.isEmpty ? columns : nonPK
            let colNames = targetCols.map { Self.quoteIdentifier($0.name) }.joined(separator: ", ")
            let placeholders = targetCols.map { _ in "?" }.joined(separator: ", ")
            let defaults: [CellValue] = targetCols.map { col in
                if col.isNullable { return .null }
                switch col.inferredType {
                case .integer: return .integer(0)
                case .real: return .real(0)
                case .boolean: return .boolean(false)
                default: return .string("")
                }
            }
            _ = try Self.executePrepared(
                on: db,
                sql: "INSERT INTO \(Self.quoteIdentifier(tableName)) (\(colNames)) VALUES (\(placeholders))",
                bindings: defaults,
                maxRows: 0
            )
        }
    }

    public func deleteRow(tableName: String, rowID: String) throws {
        guard !isReadOnly, let db else { throw MegaDBError.readOnlySource("SQLite database is opened read-only.") }
        guard let alias = ensureKeysetMeta(for: tableName).rowIDName else { throw MegaDBError.editFailed("This table has no row IDs.") }
        let sql = "DELETE FROM \(Self.quoteIdentifier(tableName)) WHERE \(alias) = ?"
        let result = try Self.executePrepared(on: db, sql: sql, bindings: [.string(rowID)], maxRows: 0)
        guard result.affectedRows != 0 else { throw MegaDBError.editFailed("The row is no longer in the table.") }
        writes += 1
        if let id = Int64(rowID) { keysetCache[tableName]?.shift(after: id, by: -1) }
        refreshEdges(of: tableName)
    }

    private func rowInserted(into tableName: String) {
        writes += 1
        if let db { keysetCache[tableName]?.shift(after: sqlite3_last_insert_rowid(db), by: 1) }
        refreshEdges(of: tableName)
    }

    /// Reads the table's first and last rowid again and keeps the row positions.
    private func refreshEdges(of tableName: String) {
        guard let anchors = keysetCache.removeValue(forKey: tableName)?.anchors else { return }
        _ = ensureKeysetMeta(for: tableName)
        keysetCache[tableName]?.anchors = anchors
    }

    // MARK: - Non-Blocking Column Statistics (Sampled on Giant Tables)

    public func computeColumnStatistics(tableName: String, columnName: String, exact: Bool = false) async throws -> ColumnStatistics {
        let est = (try? fastEstimatedRowCount(for: tableName)) ?? (count: 0, isExact: true)
        let useSample = !exact && est.count > 200_000
        let sampleLimit = 100_000
        let dbPath = self.url.path
        let qTable = Self.quoteIdentifier(tableName)
        let qCol = Self.quoteIdentifier(columnName)
        let interruptBox = SQLiteInterruptBox()

        // Run OFF-ACTOR on a separate read-only connection so browsing never blocks!
        let task = Task.detached(priority: .utility) { () throws -> ColumnStatistics in
            let ro = try Self.openReadOnlyConnection(path: dbPath)
            interruptBox.attach(ro)
            defer {
                interruptBox.detach()
                sqlite3_close(ro)
            }

            let sourceExpr = useSample ? "(SELECT \(qCol) FROM \(qTable) LIMIT \(sampleLimit))" : qTable
            let summarySQL = """
            SELECT
                COUNT(*),
                COUNT(\(qCol)),
                COUNT(DISTINCT \(qCol)),
                MIN(\(qCol)),
                MAX(\(qCol)),
                AVG(CASE WHEN typeof(\(qCol)) IN ('integer', 'real') THEN \(qCol) END)
            FROM \(sourceExpr)
            """
            let summary = try Self.executePrepared(on: ro, sql: summarySQL, bindings: [], maxRows: 1)
            let vals = summary.rows.first?.values ?? []
            let total = vals.count > 0 ? Int(vals[0].rawStringValue) ?? 0 : 0
            let nonNull = vals.count > 1 ? Int(vals[1].rawStringValue) ?? 0 : 0
            let distinct = vals.count > 2 ? Int(vals[2].rawStringValue) ?? 0 : 0
            let minVal = vals.count > 3 && !vals[3].isNull ? vals[3].displayText : nil
            let maxVal = vals.count > 4 && !vals[4].isNull ? vals[4].displayText : nil
            let avgNum: Double? = (vals.count > 5 && !vals[5].isNull) ? Double(vals[5].rawStringValue) : nil

            let topSQL = """
            SELECT CAST(\(qCol) AS TEXT) AS val, COUNT(*) AS cnt
            FROM \(sourceExpr)
            WHERE \(qCol) IS NOT NULL
            GROUP BY \(qCol)
            ORDER BY cnt DESC
            LIMIT 8
            """
            let topRes = try Self.executePrepared(on: ro, sql: topSQL, bindings: [], maxRows: 8)
            let topValues = topRes.rows.compactMap { row -> ColumnValueFrequency? in
                guard row.values.count >= 2 else { return nil }
                return ColumnValueFrequency(value: row.values[0].displayText, count: Int(row.values[1].rawStringValue) ?? 0)
            }

            return ColumnStatistics(
                columnName: columnName,
                sampleSize: total,
                isExact: !useSample,
                nonNullCount: nonNull,
                nullCount: max(0, total - nonNull),
                distinctCount: distinct,
                minValue: minVal,
                maxValue: maxVal,
                averageNumeric: avgNum,
                topValues: topValues
            )
        }

        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            interruptBox.interrupt()
            task.cancel()
        }
    }

    // MARK: - Arbitrary SQL Execution

    public func executeScript(_ sql: String) throws {
        guard let db else { throw MegaDBError.sqliteError("Database closed") }
        keysetCache.removeAll()
        writes += 1
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errPtr)
        if rc != SQLITE_OK {
            let msg = errPtr.map { String(cString: $0) } ?? Self.errorMessage(for: db)
            if let errPtr { sqlite3_free(errPtr) }
            throw MegaDBError.sqliteError(msg)
        }
    }

    /// Runs each statement on its own and returns the errors of those that failed; the others stay.
    func executeEach(_ statements: [String]) throws -> [String] {
        guard let db else { throw MegaDBError.sqliteError("Database closed") }
        keysetCache.removeAll()
        writes += 1
        var errors: [String] = []
        for sql in statements where sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK { errors.append(Self.errorMessage(for: db)) }
        return errors
    }

    /// Stops this connection from opening other database files (ATTACH, VACUUM INTO) while it runs somebody's dump.
    func setAttachAllowed(_ allowed: Bool) {
        if let db { sqlite3_limit(db, SQLITE_LIMIT_ATTACHED, allowed ? 10 : 0) }
    }

    public func executeSQL(_ sql: String, maxRows: Int = 50_000) throws -> SQLQueryResult {
        guard let db else { throw MegaDBError.sqliteError("Database closed") }
        return try Self.executePrepared(on: db, sql: sql, bindings: [], maxRows: maxRows)
    }

    /// Runs user SQL Console queries. Statements that only read run off-actor so browsing stays responsive; as soon
    /// as one of them writes, all of them run on the main connection.
    public func executeUserSQL(_ sql: String, maxRows: Int = 50_000) async throws -> SQLQueryResult {
        let dbPath = self.url.path
        let interruptBox = SQLiteInterruptBox()
        let task = Task.detached(priority: .userInitiated) { () throws -> SQLQueryResult? in
            let ro = try Self.openReadOnlyConnection(path: dbPath)
            interruptBox.attach(ro)
            defer {
                interruptBox.detach()
                sqlite3_close(ro)
            }
            return try Self.executeAll(on: ro, sql: sql, maxRows: maxRows, onlyReading: true)
        }
        let read = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            interruptBox.interrupt()
            task.cancel()
        }
        if let read { return read }

        guard let db else { throw MegaDBError.sqliteError("Database closed") }
        keysetCache.removeAll()
        writes += 1
        interruptBox.attach(db)
        defer { interruptBox.detach() }
        return try await withTaskCancellationHandler {
            try runAll(sql, maxRows: maxRows)
        } onCancel: {
            interruptBox.interrupt()
        }
    }

    private func runAll(_ sql: String, maxRows: Int) throws -> SQLQueryResult {
        guard let db, let result = try Self.executeAll(on: db, sql: sql, maxRows: maxRows, onlyReading: false) else {
            throw MegaDBError.sqliteError("Database closed")
        }
        return result
    }

    /// Runs every statement in `sql` and returns the last one's result. With `onlyReading`, returns nil at the first
    /// statement that would change something (it isn't run).
    private static func executeAll(on db: OpaquePointer, sql: String, maxRows: Int, onlyReading: Bool) throws -> SQLQueryResult? {
        let start = CFAbsoluteTimeGetCurrent()
        var last: SQLQueryResult?
        var changed = 0, count = 0
        var bytes = Array(sql.utf8CString)
        var position = 0
        while position < bytes.count - 1 {
            var stmt: OpaquePointer?
            let used: Int = try bytes.withUnsafeMutableBufferPointer { buffer in
                var tail: UnsafePointer<CChar>?
                let from = UnsafePointer(buffer.baseAddress! + position)
                guard sqlite3_prepare_v2(db, from, -1, &stmt, &tail) == SQLITE_OK else {
                    // A table made by an earlier statement that wasn't run because it writes.
                    throw MegaDBError.sqliteError(errorMessage(for: db))
                }
                return tail.map { from.distance(to: $0) } ?? (buffer.count - 1 - position)
            }
            position += max(1, used)
            guard let stmt else { continue }   // only a comment or white space
            defer { sqlite3_finalize(stmt) }
            if onlyReading, sqlite3_stmt_readonly(stmt) == 0 || !isPlainRead(stmt) { return nil }
            let result = try run(stmt, on: db, bindings: [], maxRows: maxRows)
            changed += result.affectedRows ?? 0
            count += 1
            last = result
        }
        guard let last else {
            return SQLQueryResult(columns: [], rows: [], totalRowCount: 0, elapsedSeconds: 0, affectedRows: 0, message: "Nothing to run.")
        }
        guard count > 1 else { return last }
        return SQLQueryResult(
            columns: last.columns, rows: last.rows, totalRowCount: last.totalRowCount,
            elapsedSeconds: CFAbsoluteTimeGetCurrent() - start, affectedRows: last.columns.isEmpty ? changed : nil,
            message: last.columns.isEmpty ? "\(count) statements executed (\(changed) rows affected)." : nil
        )
    }

    /// SQLite calls BEGIN, ATTACH and some PRAGMAs read-only, but they only make sense on the main connection.
    private static func isPlainRead(_ stmt: OpaquePointer) -> Bool {
        guard let text = sqlite3_sql(stmt).map({ String(cString: $0) }) else { return false }
        var words = text[...]
        while true {
            words = words.drop { $0.isWhitespace || $0 == "(" }
            if words.hasPrefix("--") { words = words.drop { !$0.isNewline } }
            else if words.hasPrefix("/*"), let end = words.range(of: "*/") { words = words[end.upperBound...] }
            else { break }
        }
        let first = words.prefix { $0.isLetter }.uppercased()
        return ["SELECT", "WITH", "VALUES", "EXPLAIN"].contains(first) || (first == "PRAGMA" && !text.contains("="))
    }

    private static func executePrepared(
        on db: OpaquePointer,
        sql: String,
        bindings: [CellValue],
        maxRows: Int
    ) throws -> SQLQueryResult {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw MegaDBError.sqliteError(errorMessage(for: db))
        }
        defer { sqlite3_finalize(stmt) }
        return try run(stmt, on: db, bindings: bindings, maxRows: maxRows)
    }

    private static func run(_ stmt: OpaquePointer, on db: OpaquePointer, bindings: [CellValue], maxRows: Int) throws -> SQLQueryResult {
        let start = CFAbsoluteTimeGetCurrent()
        let onlyReads = sqlite3_stmt_readonly(stmt) != 0
        bind(bindings, to: stmt)

        let colCount = Int(sqlite3_column_count(stmt))
        var cols: [ColumnDescriptor] = []
        cols.reserveCapacity(colCount)
        for c in 0..<colCount {
            let name = sqlite3_column_name(stmt, Int32(c)).map { String(cString: $0) } ?? "Column \(c + 1)"
            let decl = sqlite3_column_decltype(stmt, Int32(c)).map { String(cString: $0) } ?? ""
            cols.append(ColumnDescriptor(index: c, name: name, declaredType: decl, inferredType: mapDeclaredType(decl)))
        }

        var rows: [TableRow] = []
        var rowIndex = 0
        while true {
            if rowIndex & 0x3FF == 0 && Task.isCancelled {
                throw MegaDBError.cancelled
            }
            let step = sqlite3_step(stmt)
            if step == SQLITE_ROW {
                if maxRows > 0 && rows.count < maxRows {
                    var vals: [CellValue] = []
                    vals.reserveCapacity(colCount)
                    for c in 0..<colCount {
                        vals.append(readColumn(stmt: stmt, index: Int32(c)))
                    }
                    rows.append(TableRow(rowIndex: rowIndex, values: vals))
                }
                rowIndex += 1
                // A statement that writes must run to its end even when its RETURNING rows aren't all shown.
                if maxRows > 0 && rows.count >= maxRows && onlyReads { break }
            } else if step == SQLITE_DONE {
                break
            } else if step == SQLITE_INTERRUPT {
                throw MegaDBError.cancelled
            } else {
                throw MegaDBError.sqliteError(errorMessage(for: db))
            }
        }

        let elapsed = CFAbsoluteTimeGetCurrent() - start
        let changes = colCount == 0 ? (onlyReads ? 0 : Int(sqlite3_changes(db))) : nil
        return SQLQueryResult(
            columns: cols, rows: rows, totalRowCount: rows.count,
            elapsedSeconds: elapsed, affectedRows: changes,
            message: colCount == 0 ? "Statement executed (\(changes ?? 0) rows affected)." : nil
        )
    }

    private static func bind(_ bindings: [CellValue], to stmt: OpaquePointer) {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (idx, val) in bindings.enumerated() {
            let pos = Int32(idx + 1)
            switch val {
            case .null: sqlite3_bind_null(stmt, pos)
            case .integer(let v): sqlite3_bind_int64(stmt, pos, v)
            case .real(let v): sqlite3_bind_double(stmt, pos, v)
            case .boolean(let b): sqlite3_bind_int(stmt, pos, b ? 1 : 0)
            case .string(var s): s.withUTF8 { text in
                // With its length: a zero byte in the text must not cut it short.
                _ = sqlite3_bind_text64(stmt, pos, UnsafeRawPointer(text.baseAddress)?.assumingMemoryBound(to: CChar.self) ?? emptyText,
                                        UInt64(text.count), transient, UInt8(SQLITE_UTF8))
            }
            case .blob(let d):
                d.withUnsafeBytes { ptr in
                    _ = sqlite3_bind_blob(stmt, pos, ptr.baseAddress, Int32(d.count), transient)
                }
            }
        }
    }

    private nonisolated(unsafe) static let emptyText: UnsafePointer<CChar> = {
        let p = UnsafeMutablePointer<CChar>.allocate(capacity: 1)
        p.pointee = 0
        return UnsafePointer(p)
    }()

    private static func readColumn(stmt: OpaquePointer?, index: Int32) -> CellValue {
        switch sqlite3_column_type(stmt, index) {
        case SQLITE_NULL: return .null
        case SQLITE_INTEGER: return .integer(sqlite3_column_int64(stmt, index))
        case SQLITE_FLOAT: return .real(sqlite3_column_double(stmt, index))
        case SQLITE_BLOB:
            let count = Int(sqlite3_column_bytes(stmt, index))
            if let ptr = sqlite3_column_blob(stmt, index), count > 0 {
                return .blob(Data(bytes: ptr, count: count))
            }
            return .blob(Data())
        default:
            guard let text = sqlite3_column_text(stmt, index) else { return .string("") }
            return .string(String(decoding: UnsafeBufferPointer(start: text, count: Int(sqlite3_column_bytes(stmt, index))), as: UTF8.self))
        }
    }

    private static func buildWhereClause(columns: [ColumnDescriptor], query: TableQueryState) -> (String, [CellValue]) {
        var clauses: [String] = []
        var bindings: [CellValue] = []

        let search = query.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !search.isEmpty && !columns.isEmpty {
            let likePattern = "%\(search)%"
            let orParts = columns.map { col -> String in
                bindings.append(.string(likePattern))
                return "CAST(\(quoteIdentifier(col.name)) AS TEXT) LIKE ?"
            }
            clauses.append("(" + orParts.joined(separator: " OR ") + ")")
        }

        for filter in query.activeFilters {
            let col = quoteIdentifier(filter.columnName)
            switch filter.op {
            case .isNull:
                clauses.append("(\(col) IS NULL OR CAST(\(col) AS TEXT) = '')")
            case .isNotNull:
                clauses.append("(\(col) IS NOT NULL AND CAST(\(col) AS TEXT) != '')")
            case .contains:
                clauses.append("CAST(\(col) AS TEXT) LIKE ?")
                bindings.append(.string("%\(filter.value)%"))
            case .notContains:
                clauses.append("(\(col) IS NULL OR CAST(\(col) AS TEXT) NOT LIKE ?)")
                bindings.append(.string("%\(filter.value)%"))
            case .equals:
                clauses.append("CAST(\(col) AS TEXT) = ?")
                bindings.append(.string(filter.value))
            case .notEquals:
                clauses.append("(\(col) IS NULL OR CAST(\(col) AS TEXT) != ?)")
                bindings.append(.string(filter.value))
            case .startsWith:
                clauses.append("CAST(\(col) AS TEXT) LIKE ?")
                bindings.append(.string("\(filter.value)%"))
            case .endsWith:
                clauses.append("CAST(\(col) AS TEXT) LIKE ?")
                bindings.append(.string("%\(filter.value)"))
            case .greaterThan:
                clauses.append("\(col) > ?")
                bindings.append(numericOrString(filter.value))
            case .greaterOrEqual:
                clauses.append("\(col) >= ?")
                bindings.append(numericOrString(filter.value))
            case .lessThan:
                clauses.append("\(col) < ?")
                bindings.append(numericOrString(filter.value))
            case .lessOrEqual:
                clauses.append("\(col) <= ?")
                bindings.append(numericOrString(filter.value))
            }
        }

        if clauses.isEmpty { return ("", []) }
        return (" WHERE " + clauses.joined(separator: " AND "), bindings)
    }

    private static func numericOrString(_ s: String) -> CellValue {
        if let i = Int64(s) { return .integer(i) }
        if let d = Double(s) { return .real(d) }
        return .string(s)
    }

    private static func errorMessage(for db: OpaquePointer) -> String {
        String(cString: sqlite3_errmsg(db))
    }

    public static func quoteIdentifier(_ name: String) -> String {
        "\"\(name.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    private static func mapDeclaredType(_ decl: String) -> ColumnDataType {
        let up = decl.uppercased()
        if up.contains("INT") { return .integer }
        if up.contains("REAL") || up.contains("FLOA") || up.contains("DOUB") || up.contains("NUM") || up.contains("DEC") { return .real }
        if up.contains("BOOL") { return .boolean }
        if up.contains("DATE") || up.contains("TIME") { return .date }
        if up.contains("JSON") { return .json }
        if up.contains("BLOB") || up.contains("BIN") { return .blob }
        return .text
    }

    // MARK: - Reading a whole table once

    /// Rows in order, for exports: one statement on its own connection, so nothing is skipped or repeated, however
    /// the row numbers are spread, and later pages cost no more than the first.
    public func makeRowStream(tableName: String, columns: [ColumnDescriptor], query: TableQueryState) throws -> SQLiteRowStream {
        let quoted = Self.quoteIdentifier(tableName)
        let (whereClause, bindings) = Self.buildWhereClause(columns: columns, query: query)
        var order = ""
        if let sort = query.sort {
            order = " ORDER BY \(Self.quoteIdentifier(sort.columnName)) \(sort.ascending ? "ASC" : "DESC")"
        } else if whereClause.isEmpty, let rowID = ensureKeysetMeta(for: tableName).rowIDName {
            order = " ORDER BY \(rowID)"
        }
        let connection = try Self.openReadOnlyConnection(path: url.path)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(connection, "SELECT * FROM \(quoted)\(whereClause)\(order)", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            let message = Self.errorMessage(for: connection)
            sqlite3_close(connection)
            throw MegaDBError.sqliteError(message)
        }
        Self.bind(bindings, to: stmt)
        return SQLiteRowStream(connection: connection, statement: stmt)
    }

    /// See `makeRowStream`.
    public final class SQLiteRowStream: @unchecked Sendable {
        private let lock = NSLock()
        private let connection: OpaquePointer
        private let statement: OpaquePointer
        private var index = 0
        private var isDone = false

        fileprivate init(connection: OpaquePointer, statement: OpaquePointer) {
            self.connection = connection
            self.statement = statement
        }

        deinit {
            sqlite3_finalize(statement)
            sqlite3_close(connection)
        }

        /// The next rows, or an empty array after the last one.
        public func next(_ count: Int) throws -> [TableRow] {
            try lock.withLock {
                var rows: [TableRow] = []
                let width = sqlite3_column_count(statement)
                while rows.count < count, !isDone {
                    switch sqlite3_step(statement) {
                    case SQLITE_ROW:
                        rows.append(TableRow(rowIndex: index, values: (0..<width).map { SQLiteEngine.readColumn(stmt: statement, index: $0) }))
                        index += 1
                    case SQLITE_DONE: isDone = true
                    default: throw MegaDBError.sqliteError(SQLiteEngine.errorMessage(for: connection))
                    }
                }
                return rows
            }
        }
    }
}
