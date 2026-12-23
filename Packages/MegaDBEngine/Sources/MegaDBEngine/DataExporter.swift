import Foundation

public enum ExportFormat: String, Sendable, CaseIterable, Identifiable {
    case csv = "CSV"
    case tsv = "TSV"
    case json = "JSON"
    case jsonl = "JSON Lines"
    case sql = "SQL Script"
    case parquet = "Parquet"

    public var id: String { rawValue }

    public var fileExtension: String {
        switch self {
        case .csv: return "csv"
        case .tsv: return "tsv"
        case .json: return "json"
        case .jsonl: return "jsonl"
        case .sql: return "sql"
        case .parquet: return "parquet"
        }
    }
}

public enum DataExporter {
    /// Streams rows from a provider closure in batches so multi-GB exports stay bounded in memory.
    public static func export(
        columns: [ColumnDescriptor],
        rowCount: Int,
        tableName: String,
        format: ExportFormat,
        destinationURL: URL,
        batchSize: Int = 2048,
        fetchBatch: @Sendable (Range<Int>) async throws -> [TableRow]
    ) async throws {
        if format == .parquet {
            try await exportParquet(
                columns: columns,
                rowCount: rowCount,
                destinationURL: destinationURL,
                batchSize: batchSize,
                fetchBatch: fetchBatch
            )
            return
        }

        FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destinationURL)
        defer { try? handle.close() }

        switch format {
        case .csv:
            try await writeDelimited(columns: columns, rowCount: rowCount, delimiter: ",", handle: handle, batchSize: batchSize, fetchBatch: fetchBatch)
        case .tsv:
            try await writeDelimited(columns: columns, rowCount: rowCount, delimiter: "\t", handle: handle, batchSize: batchSize, fetchBatch: fetchBatch)
        case .json:
            try await writeJSONArray(columns: columns, rowCount: rowCount, handle: handle, batchSize: batchSize, fetchBatch: fetchBatch)
        case .jsonl:
            try await writeJSONLines(columns: columns, rowCount: rowCount, handle: handle, batchSize: batchSize, fetchBatch: fetchBatch)
        case .sql:
            try await writeSQLScript(columns: columns, rowCount: rowCount, tableName: tableName, handle: handle, batchSize: batchSize, fetchBatch: fetchBatch)
        case .parquet:
            break
        }
        try handle.synchronize()
    }

    private static func writeDelimited(
        columns: [ColumnDescriptor],
        rowCount: Int,
        delimiter: String,
        handle: FileHandle,
        batchSize: Int,
        fetchBatch: @Sendable (Range<Int>) async throws -> [TableRow]
    ) async throws {
        func escape(_ field: String) -> String {
            if field.contains(delimiter) || field.contains("\"") || field.contains("\n") || field.contains("\r") {
                return "\"\(field.replacingOccurrences(of: "\"", with: "\"\""))\""
            }
            return field
        }

        let headerLine = columns.map { escape($0.name) }.joined(separator: delimiter) + "\n"
        try handle.write(contentsOf: Data(headerLine.utf8))

        var offset = 0
        while offset < rowCount {
            try Task.checkCancellation()
            let end = min(rowCount, offset + batchSize)
            let rows = try await fetchBatch(offset..<end)
            var chunk = ""
            chunk.reserveCapacity(rows.count * 128)
            for row in rows {
                let line = (0..<columns.count).map { c in
                    c < row.values.count ? escape(row.values[c].rawStringValue) : ""
                }.joined(separator: delimiter)
                chunk.append(line)
                chunk.append("\n")
            }
            if !chunk.isEmpty {
                try handle.write(contentsOf: Data(chunk.utf8))
            }
            offset = end
        }
    }

    private static func writeJSONArray(
        columns: [ColumnDescriptor],
        rowCount: Int,
        handle: FileHandle,
        batchSize: Int,
        fetchBatch: @Sendable (Range<Int>) async throws -> [TableRow]
    ) async throws {
        try handle.write(contentsOf: Data("[\n".utf8))
        var offset = 0
        var first = true
        while offset < rowCount {
            try Task.checkCancellation()
            let end = min(rowCount, offset + batchSize)
            let rows = try await fetchBatch(offset..<end)
            for row in rows {
                var dict: [String: Any] = [:]
                for (c, col) in columns.enumerated() {
                    let cell = c < row.values.count ? row.values[c] : .null
                    dict[col.name] = jsonObject(from: cell)
                }
                let encoded = try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])
                if !first { try handle.write(contentsOf: Data(",\n".utf8)) }
                first = false
                try handle.write(contentsOf: Data("  ".utf8))
                try handle.write(contentsOf: encoded)
            }
            offset = end
        }
        try handle.write(contentsOf: Data("\n]\n".utf8))
    }

    private static func writeJSONLines(
        columns: [ColumnDescriptor],
        rowCount: Int,
        handle: FileHandle,
        batchSize: Int,
        fetchBatch: @Sendable (Range<Int>) async throws -> [TableRow]
    ) async throws {
        var offset = 0
        while offset < rowCount {
            try Task.checkCancellation()
            let end = min(rowCount, offset + batchSize)
            let rows = try await fetchBatch(offset..<end)
            for row in rows {
                var dict: [String: Any] = [:]
                for (c, col) in columns.enumerated() {
                    let cell = c < row.values.count ? row.values[c] : .null
                    dict[col.name] = jsonObject(from: cell)
                }
                let encoded = try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])
                try handle.write(contentsOf: encoded)
                try handle.write(contentsOf: Data("\n".utf8))
            }
            offset = end
        }
    }

    private static func writeSQLScript(
        columns: [ColumnDescriptor],
        rowCount: Int,
        tableName: String,
        handle: FileHandle,
        batchSize: Int,
        fetchBatch: @Sendable (Range<Int>) async throws -> [TableRow]
    ) async throws {
        let safeTable = tableName.isEmpty ? "exported_table" : tableName
        let qTable = SQLiteEngine.quoteIdentifier(safeTable)

        let colDefs = columns.map { col -> String in
            let typeName: String
            switch col.inferredType {
            case .integer: typeName = "INTEGER"
            case .real: typeName = "REAL"
            case .boolean: typeName = "BOOLEAN"
            case .blob: typeName = "BLOB"
            default: typeName = "TEXT"
            }
            return "  \(SQLiteEngine.quoteIdentifier(col.name)) \(typeName)"
        }.joined(separator: ",\n")

        let createStmt = "CREATE TABLE IF NOT EXISTS \(qTable) (\n\(colDefs)\n);\n\n"
        try handle.write(contentsOf: Data(createStmt.utf8))

        let colList = columns.map { SQLiteEngine.quoteIdentifier($0.name) }.joined(separator: ", ")
        var offset = 0
        while offset < rowCount {
            try Task.checkCancellation()
            let end = min(rowCount, offset + batchSize)
            let rows = try await fetchBatch(offset..<end)
            var sqlChunk = ""
            sqlChunk.reserveCapacity(rows.count * 128)
            for row in rows {
                let vals = (0..<columns.count).map { c -> String in
                    let cell = c < row.values.count ? row.values[c] : .null
                    return sqlLiteral(cell)
                }.joined(separator: ", ")
                sqlChunk.append("INSERT INTO \(qTable) (\(colList)) VALUES (\(vals));\n")
            }
            if !sqlChunk.isEmpty {
                try handle.write(contentsOf: Data(sqlChunk.utf8))
            }
            offset = end
        }
    }

    private static func exportParquet(
        columns: [ColumnDescriptor],
        rowCount: Int,
        destinationURL: URL,
        batchSize: Int,
        fetchBatch: @Sendable (Range<Int>) async throws -> [TableRow]
    ) async throws {
        // Stage to a temporary CSV and stream-convert via DuckDB COPY TO PARQUET
        let tempCSV = FileManager.default.temporaryDirectory
            .appendingPathComponent("megadb-parquet-stage-\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: tempCSV) }

        FileManager.default.createFile(atPath: tempCSV.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tempCSV)
        try await writeDelimited(columns: columns, rowCount: rowCount, delimiter: ",", handle: handle, batchSize: batchSize, fetchBatch: fetchBatch)
        try handle.close()

        let duck = try DuckDBEngine(url: nil)
        try await duck.exportToParquet(
            querySQL: "SELECT * FROM read_csv_auto(\(DuckDBEngine.escapeLiteral(tempCSV.path)), header=true)",
            destinationURL: destinationURL
        )
    }

    private static func jsonObject(from cell: CellValue) -> Any {
        switch cell {
        case .null: return NSNull()
        case .integer(let v): return v
        case .real(let v): return v.isFinite ? v : String(v)
        case .boolean(let b): return b
        case .string(let s): return s
        case .blob(let d): return d.base64EncodedString()
        }
    }

    private static func sqlLiteral(_ cell: CellValue) -> String {
        switch cell {
        case .null: return "NULL"
        case .integer(let v): return String(v)
        case .real(let v): return v.isFinite ? String(v) : "'\(v)'"
        case .boolean(let b): return b ? "1" : "0"
        case .string(let s): return "'\(s.replacingOccurrences(of: "'", with: "''"))'"
        case .blob(let d): return "X'\(d.map { String(format: "%02x", $0) }.joined())'"
        }
    }
}
