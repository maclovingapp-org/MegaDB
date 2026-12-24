import DuckDB
import Foundation

/// Embedded DuckDB engine powering `.duckdb` databases, `.parquet` files, analytical SQL queries
/// across any opened CSV/TSV/JSON/Parquet/SQLite/DuckDB file, and Parquet exports.
/// Uses dedicated connections for background stats & user SQL so table scrolling stays responsive.
public actor DuckDBEngine {
    public let url: URL?
    public let isReadOnly: Bool
    private let database: Database
    private let connection: Connection

    public init(url: URL? = nil, readOnly: Bool = false) throws {
        self.url = url
        do {
            // An opened file is untrusted: nothing in it may download or load extensions (httpfs would let a view
            // send data out). These are this build's defaults; set here so a later DuckDB can't change them.
            // INSTALL and LOAD typed in the console still work.
            let configuration = Database.Configuration()
            for (key, value) in [("autoinstall_known_extensions", "false"), ("autoload_known_extensions", "false"),
                                 ("allow_unsigned_extensions", "false")] {
                try configuration.setValue(value, forKey: key)
            }
            if readOnly { try configuration.setValue("READ_ONLY", forKey: "access_mode") }
            if let url {
                self.database = try Database(store: .file(at: url), configuration: configuration)
                self.isReadOnly = readOnly
            } else {
                self.database = try Database(store: .inMemory, configuration: configuration)
                self.isReadOnly = false
            }
            self.connection = try database.connect()
        } catch {
            throw MegaDBError.duckdbError(error.localizedDescription)
        }
    }

    // MARK: - Introspection

    public func listTables() throws -> [TableReference] {
        let sql = """
        SELECT table_schema, table_name, table_type
        FROM information_schema.tables
        WHERE table_schema NOT IN ('information_schema', 'pg_catalog')
        ORDER BY table_schema, table_name
        """
        let res = try Self.runSQL(on: connection, sql: sql, maxRows: 5000)
        return res.rows.compactMap { row in
            guard row.values.count >= 3 else { return nil }
            let schema = row.values[0].rawStringValue
            let name = row.values[1].rawStringValue
            let typeStr = row.values[2].rawStringValue.uppercased()
            let kind: TableObjectKind = typeStr.contains("VIEW") ? .view : .table
            return TableReference(schema: schema, name: name, kind: kind)
        }
    }

    public func columns(for qualifiedSource: String) throws -> [ColumnDescriptor] {
        let res = try Self.runSQL(on: connection, sql: "DESCRIBE SELECT * FROM \(qualifiedSource)", maxRows: 2048)
        return res.rows.enumerated().map { idx, row in
            let name = row.values.count > 0 ? row.values[0].rawStringValue : "Column \(idx + 1)"
            let decl = row.values.count > 1 ? row.values[1].rawStringValue : ""
            let nullable = row.values.count > 2 ? (row.values[2].rawStringValue.uppercased() != "NO") : true
            let pk = row.values.count > 3 ? row.values[3].rawStringValue.uppercased().contains("PRI") : false
            return ColumnDescriptor(
                index: idx, name: name, declaredType: decl,
                inferredType: Self.mapType(decl), isPrimaryKey: pk, isNullable: nullable
            )
        }
    }

    public func registerFileView(viewName: String, fileURL: URL, format: DataSourceFormat, csvOptions: CSVParseOptions? = nil) throws {
        let escapedPath = Self.escapeLiteral(fileURL.path)
        let qView = Self.quoteIdentifier(viewName)
        let sql: String
        switch format {
        case .parquet:
            sql = "CREATE OR REPLACE VIEW \(qView) AS SELECT * FROM read_parquet(\(escapedPath))"
        case .csv, .tsv:
            let delim = csvOptions.map { String(UnicodeScalar($0.delimiter)) } ?? (format == .tsv ? "\t" : ",")
            let header = (csvOptions?.hasHeaderRow ?? true) ? "true" : "false"
            sql = "CREATE OR REPLACE VIEW \(qView) AS SELECT * FROM read_csv_auto(\(escapedPath), delim=\(Self.escapeLiteral(delim)), header=\(header), ignore_errors=true)"
        case .json, .jsonl:
            sql = "CREATE OR REPLACE VIEW \(qView) AS SELECT * FROM read_json_auto(\(escapedPath), ignore_errors=true)"
        default:
            throw MegaDBError.unsupportedFormat("DuckDB view registration does not support \(format.displayName)")
        }
        _ = try Self.runSQL(on: connection, sql: sql, maxRows: 0)
    }

    public func rowCount(for qualifiedSource: String, columns: [ColumnDescriptor], query: TableQueryState) throws -> Int {
        let whereClause = buildWhereClause(columns: columns, query: query)
        let res = try Self.runSQL(on: connection, sql: "SELECT COUNT(*) FROM \(qualifiedSource)\(whereClause)", maxRows: 1)
        if let first = res.rows.first?.values.first {
            return Int(first.rawStringValue) ?? 0
        }
        return 0
    }

    public func fetchRows(
        for qualifiedSource: String,
        columns: [ColumnDescriptor],
        range: Range<Int>,
        query: TableQueryState,
        includeRowID: Bool
    ) throws -> [TableRow] {
        guard !range.isEmpty else { return [] }
        // A column with that name hides DuckDB's own row ID, and an edit would go to every row with the same value.
        let includeRowID = includeRowID && !columns.contains { $0.name.lowercased() == "rowid" }
        let whereClause = buildWhereClause(columns: columns, query: query)
        var orderClause = ""
        if let sort = query.sort {
            // Rows with equal values come back in any order, a different one for each page, unless something breaks the tie.
            let ties = includeRowID ? ["rowid"] : columns.map { Self.quoteIdentifier($0.name) }
            orderClause = " ORDER BY \(([Self.quoteIdentifier(sort.columnName) + (sort.ascending ? " ASC" : " DESC")] + ties).joined(separator: ", "))"
        }
        let values = columns.isEmpty ? "*" : columns.map { Self.readable(Self.quoteIdentifier($0.name), type: $0.declaredType) }.joined(separator: ", ")
        let selectList = includeRowID ? "rowid AS __megadb_rowid__, \(values)" : values
        let sql = "SELECT \(selectList) FROM \(qualifiedSource)\(whereClause)\(orderClause) LIMIT \(range.count) OFFSET \(range.lowerBound)"
        let res = try Self.runSQL(on: connection, sql: sql, maxRows: range.count)

        return res.rows.enumerated().map { offset, row in
            if includeRowID && !row.values.isEmpty {
                let rid = row.values[0].rawStringValue
                return TableRow(rowIndex: range.lowerBound + offset, recordID: rid, values: Array(row.values.dropFirst()))
            }
            return TableRow(rowIndex: range.lowerBound + offset, recordID: nil, values: row.values)
        }
    }

    public func updateCell(qualifiedTable: String, columnName: String, newValue: CellValue, rowID: String) throws {
        guard !isReadOnly else { throw MegaDBError.readOnlySource("DuckDB database is read-only.") }
        let valueLiteral = Self.sqlLiteral(newValue)
        let sql = "UPDATE \(qualifiedTable) SET \(Self.quoteIdentifier(columnName)) = \(valueLiteral) WHERE rowid = \(rowID)"
        _ = try Self.runSQL(on: connection, sql: sql, maxRows: 0)
    }

    public func deleteRow(qualifiedTable: String, rowID: String) throws {
        guard !isReadOnly else { throw MegaDBError.readOnlySource("DuckDB database is read-only.") }
        _ = try Self.runSQL(on: connection, sql: "DELETE FROM \(qualifiedTable) WHERE rowid = \(rowID)", maxRows: 0)
    }

    /// Writes a table straight to Parquet, with its own column types.
    public func exportToParquet(qualifiedSource: String, columns: [ColumnDescriptor], query: TableQueryState, destinationURL: URL) throws {
        var sql = "SELECT * FROM \(qualifiedSource)\(buildWhereClause(columns: columns, query: query))"
        if let sort = query.sort { sql += " ORDER BY \(Self.quoteIdentifier(sort.columnName)) \(sort.ascending ? "ASC" : "DESC")" }
        try exportToParquet(querySQL: sql, destinationURL: destinationURL)
    }

    public func exportToParquet(querySQL: String, destinationURL: URL) throws {
        let escaped = Self.escapeLiteral(destinationURL.path)
        _ = try Self.runSQL(on: connection, sql: "COPY (\(querySQL)) TO \(escaped) (FORMAT PARQUET)", maxRows: 0)
    }

    /// Runs column statistics on a separate connection (sampled on tables > 200K rows unless `exact == true`) so scrolling stays fluid.
    public func computeColumnStatistics(qualifiedSource: String, columnName: String, exact: Bool = false) async throws -> ColumnStatistics {
        let statsConn: Connection
        do {
            statsConn = try database.connect()
        } catch {
            statsConn = connection
        }

        let qCol = Self.quoteIdentifier(columnName)
        let task = Task.detached(priority: .utility) { () throws -> ColumnStatistics in
            let countRes = try Self.runSQL(on: statsConn, sql: "SELECT COUNT(*)::BIGINT FROM \(qualifiedSource)", maxRows: 1)
            let totalRows = Int(countRes.rows.first?.values.first?.rawStringValue ?? "0") ?? 0
            let useSample = !exact && totalRows > 200_000
            let src = useSample ? "(SELECT \(qCol) FROM \(qualifiedSource) LIMIT 100000)" : qualifiedSource

            let sql = """
            SELECT
                COUNT(*)::BIGINT,
                COUNT(\(qCol))::BIGINT,
                COUNT(DISTINCT \(qCol))::BIGINT,
                MIN(\(qCol))::VARCHAR,
                MAX(\(qCol))::VARCHAR,
                AVG(TRY_CAST(\(qCol) AS DOUBLE))
            FROM \(src)
            """
            let res = try Self.runSQL(on: statsConn, sql: sql, maxRows: 1)
            let v = res.rows.first?.values ?? []
            let sampleTotal = v.count > 0 ? Int(v[0].rawStringValue) ?? 0 : 0
            let nonNull = v.count > 1 ? Int(v[1].rawStringValue) ?? 0 : 0
            let distinct = v.count > 2 ? Int(v[2].rawStringValue) ?? 0 : 0
            let minVal = v.count > 3 && !v[3].isNull ? v[3].displayText : nil
            let maxVal = v.count > 4 && !v[4].isNull ? v[4].displayText : nil
            let avgNum = v.count > 5 && !v[5].isNull ? Double(v[5].rawStringValue) : nil

            let topSQL = """
            SELECT CAST(\(qCol) AS VARCHAR) AS val, COUNT(*)::BIGINT AS cnt
            FROM \(src)
            WHERE \(qCol) IS NOT NULL
            GROUP BY \(qCol)
            ORDER BY cnt DESC
            LIMIT 8
            """
            let topRes = try Self.runSQL(on: statsConn, sql: topSQL, maxRows: 8)
            let topVals = topRes.rows.compactMap { row -> ColumnValueFrequency? in
                guard row.values.count >= 2 else { return nil }
                return ColumnValueFrequency(value: row.values[0].displayText, count: Int(row.values[1].rawStringValue) ?? 0)
            }

            return ColumnStatistics(
                columnName: columnName, sampleSize: sampleTotal, isExact: !useSample,
                nonNullCount: nonNull, nullCount: max(0, sampleTotal - nonNull),
                distinctCount: distinct, minValue: minVal, maxValue: maxVal,
                averageNumeric: avgNum, topValues: topVals
            )
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    // MARK: - Core SQL Execution (Off-Actor on Dedicated Connection for User Queries)

    public func executeSQL(_ sql: String, maxRows: Int = 50_000) async throws -> SQLQueryResult {
        let queryConn: Connection
        do {
            queryConn = try database.connect()
        } catch {
            queryConn = connection
        }

        let task = Task.detached(priority: .userInitiated) { () throws -> SQLQueryResult in
            try Self.runUserSQL(on: queryConn, sql: sql, maxRows: maxRows)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// A query's whole result is held in memory, so a console query is asked only for the rows that are shown, and
    /// its other rows are counted. Values DuckDB's Swift library can't read (lists, structs, dates…) come as text.
    private static func runUserSQL(on conn: Connection, sql: String, maxRows: Int) throws -> SQLQueryResult {
        guard maxRows > 0, let query = singleQuery(sql) else { return try runSQL(on: conn, sql: sql, maxRows: maxRows) }
        let start = CFAbsoluteTimeGetCurrent()
        guard let described = try? runSQL(on: conn, sql: "DESCRIBE \(query)", maxRows: 10_000), !described.rows.isEmpty else {
            return try runSQL(on: conn, sql: sql, maxRows: maxRows)
        }
        let names = described.rows.map { $0.values[0].rawStringValue }
        let types = described.rows.map { $0.values.count > 1 ? $0.values[1].rawStringValue : "" }
        let aliases = names.indices.map { "c\($0)" }
        let select = zip(aliases, types).map { readable($0, type: $1) }.joined(separator: ", ")
        let source = "(\n\(query)\n) AS q(\(aliases.joined(separator: ", ")))"
        let page: SQLQueryResult
        do {
            page = try runSQL(on: conn, sql: "SELECT \(select) FROM \(source) LIMIT \(maxRows + 1)", maxRows: maxRows + 1)
        } catch {
            // The error should be about the query as it was typed.
            return try runSQL(on: conn, sql: sql, maxRows: maxRows)
        }
        var total = page.rows.count
        if total > maxRows {
            let counted = try runSQL(on: conn, sql: "SELECT COUNT(*) FROM \(source)", maxRows: 1)
            total = counted.rows.first?.values.first.flatMap { Int($0.rawStringValue) } ?? total
        }
        return SQLQueryResult(
            columns: names.indices.map { ColumnDescriptor(index: $0, name: names[$0], declaredType: types[$0].lowercased(), inferredType: mapType(types[$0])) },
            rows: Array(page.rows.prefix(maxRows)), totalRowCount: total,
            elapsedSeconds: CFAbsoluteTimeGetCurrent() - start
        )
    }

    /// The text without its last semicolon when it is one SELECT-like statement, or nil.
    private static func singleQuery(_ sql: String) -> String? {
        var pieces = SQLStatementSplitter.split(sql)
        pieces.removeAll { SQLStatementSplitter.firstWord(of: $0).isEmpty }
        guard pieces.count == 1, ["SELECT", "WITH", "FROM", "VALUES", "TABLE"].contains(SQLStatementSplitter.firstWord(of: pieces[0])) else { return nil }
        return pieces[0]
    }

    /// The column as it is for types that are read natively, or as DuckDB's own text for the others.
    private static func readable(_ column: String, type: String) -> String {
        let native: Set<String> = ["BOOLEAN", "TINYINT", "SMALLINT", "INTEGER", "BIGINT", "UTINYINT", "USMALLINT", "UINTEGER", "UBIGINT",
                                   "FLOAT", "DOUBLE", "VARCHAR", "BLOB"]
        return native.contains(type.uppercased()) ? column : "CAST(\(column) AS VARCHAR)"
    }

    private static func runSQL(on conn: Connection, sql: String, maxRows: Int) throws -> SQLQueryResult {
        let start = CFAbsoluteTimeGetCurrent()
        do {
            let result = try conn.query(sql)
            let colCount = Int(result.columnCount)
            let rowCount = Int(result.rowCount)

            var descriptors: [ColumnDescriptor] = []
            descriptors.reserveCapacity(colCount)
            for c in 0..<colCount {
                let idx = DBInt(c)
                let name = result.columnName(at: idx)
                let dtype = result[idx].underlyingDatabaseType
                let decl = String(describing: dtype)
                descriptors.append(ColumnDescriptor(
                    index: c, name: name, declaredType: decl, inferredType: Self.mapDuckType(dtype)
                ))
            }

            let limit = maxRows > 0 ? min(rowCount, maxRows) : 0
            var columnData: [[CellValue]] = []
            columnData.reserveCapacity(colCount)
            if limit > 0 {
                for c in 0..<colCount {
                    columnData.append(Self.extractColumn(result: result, columnIndex: DBInt(c), count: limit))
                }
            }

            var rows: [TableRow] = []
            rows.reserveCapacity(limit)
            for r in 0..<limit {
                var rowVals: [CellValue] = []
                rowVals.reserveCapacity(colCount)
                for c in 0..<colCount {
                    rowVals.append(columnData[c][r])
                }
                rows.append(TableRow(rowIndex: r, values: rowVals))
            }

            let elapsed = CFAbsoluteTimeGetCurrent() - start
            return SQLQueryResult(
                columns: descriptors, rows: rows, totalRowCount: rowCount,
                elapsedSeconds: elapsed, affectedRows: colCount == 0 ? rowCount : nil,
                message: colCount == 0 ? "Query completed." : nil
            )
        } catch {
            throw MegaDBError.duckdbError(error.localizedDescription)
        }
    }

    private static func extractColumn(result: ResultSet, columnIndex: DBInt, count: Int) -> [CellValue] {
        let dtype = result[columnIndex].underlyingDatabaseType
        var out: [CellValue] = []
        out.reserveCapacity(count)

        switch dtype {
        case .boolean:
            let col = result[columnIndex].cast(to: Bool.self)
            for r in 0..<count { out.append(col[DBInt(r)].map(CellValue.boolean) ?? .null) }
        case .tinyint:
            let col = result[columnIndex].cast(to: Int8.self)
            for r in 0..<count { out.append(col[DBInt(r)].map { .integer(Int64($0)) } ?? .null) }
        case .smallint:
            let col = result[columnIndex].cast(to: Int16.self)
            for r in 0..<count { out.append(col[DBInt(r)].map { .integer(Int64($0)) } ?? .null) }
        case .integer:
            let col = result[columnIndex].cast(to: Int32.self)
            for r in 0..<count { out.append(col[DBInt(r)].map { .integer(Int64($0)) } ?? .null) }
        case .bigint:
            let col = result[columnIndex].cast(to: Int64.self)
            for r in 0..<count { out.append(col[DBInt(r)].map(CellValue.integer) ?? .null) }
        case .utinyint:
            let col = result[columnIndex].cast(to: UInt8.self)
            for r in 0..<count { out.append(col[DBInt(r)].map { .integer(Int64($0)) } ?? .null) }
        case .usmallint:
            let col = result[columnIndex].cast(to: UInt16.self)
            for r in 0..<count { out.append(col[DBInt(r)].map { .integer(Int64($0)) } ?? .null) }
        case .uinteger:
            let col = result[columnIndex].cast(to: UInt32.self)
            for r in 0..<count { out.append(col[DBInt(r)].map { .integer(Int64($0)) } ?? .null) }
        case .ubigint:
            let col = result[columnIndex].cast(to: UInt64.self)
            for r in 0..<count {
                if let v = col[DBInt(r)] {
                    out.append(v <= UInt64(Int64.max) ? .integer(Int64(v)) : .string(String(v)))
                } else { out.append(.null) }
            }
        case .hugeint:
            let col = result[columnIndex].cast(to: IntHuge.self)
            for r in 0..<count { out.append(col[DBInt(r)].map { .string(String(describing: $0)) } ?? .null) }
        case .float:
            let col = result[columnIndex].cast(to: Float.self)
            for r in 0..<count { out.append(col[DBInt(r)].map { .real(Double($0)) } ?? .null) }
        case .double:
            let col = result[columnIndex].cast(to: Double.self)
            for r in 0..<count { out.append(col[DBInt(r)].map(CellValue.real) ?? .null) }
        case .decimal:
            let col = result[columnIndex].cast(to: Decimal.self)
            for r in 0..<count { out.append(col[DBInt(r)].map { .string(NSDecimalNumber(decimal: $0).stringValue) } ?? .null) }
        case .date:
            let col = result[columnIndex].cast(to: DuckDB.Date.self)
            for r in 0..<count { out.append(col[DBInt(r)].map { .string(String(describing: $0)) } ?? .null) }
        case .time:
            let col = result[columnIndex].cast(to: DuckDB.Time.self)
            for r in 0..<count { out.append(col[DBInt(r)].map { .string(String(describing: $0)) } ?? .null) }
        case .timestamp, .timestampS, .timestampMS, .timestampNS, .timestampTz:
            let col = result[columnIndex].cast(to: DuckDB.Timestamp.self)
            for r in 0..<count { out.append(col[DBInt(r)].map { .string(String(describing: $0)) } ?? .null) }
        case .uuid:
            let col = result[columnIndex].cast(to: UUID.self)
            for r in 0..<count { out.append(col[DBInt(r)].map { .string($0.uuidString) } ?? .null) }
        case .blob:
            let col = result[columnIndex].cast(to: Data.self)
            for r in 0..<count { out.append(col[DBInt(r)].map(CellValue.blob) ?? .null) }
        default:
            let col = result[columnIndex].cast(to: String.self)
            for r in 0..<count { out.append(col[DBInt(r)].map(CellValue.string) ?? .null) }
        }
        return out
    }

    // MARK: - SQL Helpers

    private func buildWhereClause(columns: [ColumnDescriptor], query: TableQueryState) -> String {
        var clauses: [String] = []
        let search = query.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !search.isEmpty && !columns.isEmpty {
            let lit = Self.escapeLiteral("%\(search)%")
            let parts = columns.map { "CAST(\(Self.quoteIdentifier($0.name)) AS VARCHAR) ILIKE \(lit)" }
            clauses.append("(" + parts.joined(separator: " OR ") + ")")
        }
        for f in query.activeFilters {
            let col = Self.quoteIdentifier(f.columnName)
            let lit = Self.escapeLiteral(f.value)
            switch f.op {
            case .isNull: clauses.append("(\(col) IS NULL OR CAST(\(col) AS VARCHAR) = '')")
            case .isNotNull: clauses.append("(\(col) IS NOT NULL AND CAST(\(col) AS VARCHAR) != '')")
            case .contains: clauses.append("CAST(\(col) AS VARCHAR) ILIKE \(Self.escapeLiteral("%\(f.value)%"))")
            case .notContains: clauses.append("(\(col) IS NULL OR CAST(\(col) AS VARCHAR) NOT ILIKE \(Self.escapeLiteral("%\(f.value)%")))")
            case .equals: clauses.append("CAST(\(col) AS VARCHAR) = \(lit)")
            case .notEquals: clauses.append("(\(col) IS NULL OR CAST(\(col) AS VARCHAR) != \(lit))")
            case .startsWith: clauses.append("CAST(\(col) AS VARCHAR) ILIKE \(Self.escapeLiteral("\(f.value)%"))")
            case .endsWith: clauses.append("CAST(\(col) AS VARCHAR) ILIKE \(Self.escapeLiteral("%\(f.value)"))")
            case .greaterThan: clauses.append("\(col) > \(Self.typedLiteral(f.value))")
            case .greaterOrEqual: clauses.append("\(col) >= \(Self.typedLiteral(f.value))")
            case .lessThan: clauses.append("\(col) < \(Self.typedLiteral(f.value))")
            case .lessOrEqual: clauses.append("\(col) <= \(Self.typedLiteral(f.value))")
            }
        }
        return clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")
    }

    public static func quoteIdentifier(_ name: String) -> String {
        "\"\(name.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    public static func qualifiedName(schema: String?, table: String) -> String {
        if let schema, !schema.isEmpty {
            return "\(quoteIdentifier(schema)).\(quoteIdentifier(table))"
        }
        return quoteIdentifier(table)
    }

    public static func escapeLiteral(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "''"))'"
    }

    private static func typedLiteral(_ value: String) -> String {
        if Int64(value) != nil { return value }
        // Double also reads "nan" and "0x1p3", which aren't numbers in SQL.
        if let d = Double(value), d.isFinite, value.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || [0x2B, 0x2D, 0x2E, 0x45, 0x65].contains($0) }) { return value }
        return escapeLiteral(value)
    }

    private static func sqlLiteral(_ cell: CellValue) -> String {
        switch cell {
        case .null: return "NULL"
        case .integer(let v): return String(v)
        case .real(let v): return v.isFinite ? String(v) : "'\(v)'::DOUBLE"
        case .boolean(let b): return b ? "TRUE" : "FALSE"
        case .string(let s): return escapeLiteral(s)
        case .blob(let d): return "'\(d.map { String(format: "\\x%02X", $0) }.joined())'::BLOB"
        }
    }

    private static func mapType(_ decl: String) -> ColumnDataType {
        let up = decl.uppercased()
        if up.hasSuffix("]") || up.hasPrefix("STRUCT") || up.hasPrefix("MAP") || up.hasPrefix("UNION") || up.hasPrefix("ENUM") || up == "INTERVAL" { return .text }
        if up.contains("INT") { return .integer }
        if up.contains("DOUBLE") || up.contains("FLOAT") || up.contains("DEC") || up.contains("NUM") { return .real }
        if up.contains("BOOL") { return .boolean }
        if up.contains("DATE") || up.contains("TIME") { return .date }
        if up.contains("BLOB") { return .blob }
        return .text
    }

    private static func mapDuckType(_ dtype: DatabaseType) -> ColumnDataType {
        switch dtype {
        case .boolean: return .boolean
        case .tinyint, .smallint, .integer, .bigint, .hugeint, .utinyint, .usmallint, .uinteger, .ubigint: return .integer
        case .float, .double, .decimal: return .real
        case .date, .time, .timestamp, .timestampS, .timestampMS, .timestampNS, .timestampTz: return .date
        case .blob: return .blob
        default: return .text
        }
    }
}
