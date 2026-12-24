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
    /// Streams rows from a provider closure in batches so multi-GB exports stay bounded in memory. The file appears
    /// only once all of it is written: a failed or cancelled export leaves whatever was there, and exporting over
    /// the file that is being read is safe. `rowCount` can be `Int.max` when the provider knows where the rows end.
    public static func export(
        columns: [ColumnDescriptor],
        rowCount: Int,
        tableName: String,
        format: ExportFormat,
        destinationURL: URL,
        batchSize: Int = 2048,
        fetchBatch: @Sendable (Range<Int>) async throws -> [TableRow]
    ) async throws {
        try await replacing(destinationURL) { url in
            if format == .parquet {
                try await exportParquet(columns: columns, rowCount: rowCount, destinationURL: url, batchSize: batchSize, fetchBatch: fetchBatch)
                return
            }
            try Data().write(to: url)
            let handle = try FileHandle(forWritingTo: url)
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
    }

    /// Lets `write` make the file in the system's replacement folder (a sandboxed app may not create files next to
    /// the destination), then puts it in place in one step.
    static func replacing(_ destination: URL, _ write: (URL) async throws -> Void) async throws {
        let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let temporary = folder.appendingPathComponent(destination.lastPathComponent)
        try await write(temporary)
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
    }

    /// One CSV field. Compares scalars: Swift reads CR LF as one Character that is neither, and a comma before an
    /// accent as a letter.
    public static func csvField(_ field: String, delimiter: String = ",") -> String {
        let separator = delimiter.unicodeScalars.first
        guard field.unicodeScalars.contains(where: { $0 == separator || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else { return field }
        var out = String.UnicodeScalarView()
        out.append("\"")
        for scalar in field.unicodeScalars {
            if scalar == "\"" { out.append(scalar) }
            out.append(scalar)
        }
        out.append("\"")
        return String(out)
    }

    /// The column names, with a number added where one repeats: a JSON object keeps only one value per name.
    static func uniqueNames(_ columns: [ColumnDescriptor]) -> [String] {
        var used = Set<String>()
        let all = Set(columns.map(\.name))
        return columns.map { column in
            var name = column.name
            var n = 2
            while used.contains(name) || (name != column.name && all.contains(name)) { name = "\(column.name) \(n)"; n += 1 }
            used.insert(name)
            return name
        }
    }

    private static func writeDelimited(
        columns: [ColumnDescriptor],
        rowCount: Int,
        delimiter: String,
        handle: FileHandle,
        batchSize: Int,
        fetchBatch: @Sendable (Range<Int>) async throws -> [TableRow]
    ) async throws {
        func escape(_ field: String) -> String { csvField(field, delimiter: delimiter) }

        let headerLine = columns.map { escape($0.name) }.joined(separator: delimiter) + "\n"
        try handle.write(contentsOf: Data(headerLine.utf8))

        var offset = 0
        while offset < rowCount {
            try Task.checkCancellation()
            let end = min(rowCount, offset + batchSize)
            let rows = try await fetchBatch(offset..<end)
            if rows.isEmpty { break }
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
        let names = uniqueNames(columns)
        var offset = 0
        var first = true
        while offset < rowCount {
            try Task.checkCancellation()
            let end = min(rowCount, offset + batchSize)
            let rows = try await fetchBatch(offset..<end)
            if rows.isEmpty { break }
            for row in rows {
                var dict: [String: Any] = [:]
                for (c, name) in names.enumerated() {
                    let cell = c < row.values.count ? row.values[c] : .null
                    dict[name] = jsonObject(from: cell)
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
        let names = uniqueNames(columns)
        var offset = 0
        while offset < rowCount {
            try Task.checkCancellation()
            let end = min(rowCount, offset + batchSize)
            let rows = try await fetchBatch(offset..<end)
            if rows.isEmpty { break }
            for row in rows {
                var dict: [String: Any] = [:]
                for (c, name) in names.enumerated() {
                    let cell = c < row.values.count ? row.values[c] : .null
                    dict[name] = jsonObject(from: cell)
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

        let names = uniqueNames(columns)
        let colDefs = zip(columns, names).map { col, name -> String in
            let typeName: String
            switch col.inferredType {
            case .integer: typeName = "INTEGER"
            case .real: typeName = "REAL"
            case .boolean: typeName = "BOOLEAN"
            case .blob: typeName = "BLOB"
            default: typeName = "TEXT"
            }
            return "  \(SQLiteEngine.quoteIdentifier(name)) \(typeName)"
        }.joined(separator: ",\n")

        let createStmt = "CREATE TABLE IF NOT EXISTS \(qTable) (\n\(colDefs)\n);\n\n"
        try handle.write(contentsOf: Data(createStmt.utf8))

        let colList = names.map { SQLiteEngine.quoteIdentifier($0) }.joined(separator: ", ")
        var offset = 0
        while offset < rowCount {
            try Task.checkCancellation()
            let end = min(rowCount, offset + batchSize)
            let rows = try await fetchBatch(offset..<end)
            if rows.isEmpty { break }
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

        try Data().write(to: tempCSV)
        let handle = try FileHandle(forWritingTo: tempCSV)
        let types = ParquetTypes(columns: columns)
        try await writeDelimited(columns: columns, rowCount: rowCount, delimiter: ",", handle: handle, batchSize: batchSize) { range in
            let rows = try await fetchBatch(range)
            types.look(at: rows)
            return rows
        }
        try handle.close()

        // Every type is stated: DuckDB's guess comes from the first rows, turns 00501 into 501, and fails on a later
        // row that doesn't fit it.
        let duck = try DuckDBEngine(url: nil)
        let names = uniqueNames(columns)
        let schema = zip(names, types.names).map { "\(DuckDBEngine.escapeLiteral($0)): '\($1)'" }.joined(separator: ", ")
        try await duck.exportToParquet(
            querySQL: "SELECT * FROM read_csv(\(DuckDBEngine.escapeLiteral(tempCSV.path)), header=true, auto_detect=false, delim=',', quote='\"', escape='\"', max_line_size=268435456, columns={\(schema)})",
            destinationURL: destinationURL
        )
    }

    /// The narrowest Parquet type that keeps every value of each column exactly as it is.
    private final class ParquetTypes: @unchecked Sendable {
        private let lock = NSLock()
        private var isInteger: [Bool], isReal: [Bool], isBoolean: [Bool], isDate: [Bool], isTimestamp: [Bool], hasValue: [Bool]

        init(columns: [ColumnDescriptor]) {
            let all = [Bool](repeating: true, count: columns.count)
            isInteger = all; isReal = all; isBoolean = all
            isDate = columns.map { $0.inferredType == .date }
            isTimestamp = isDate
            hasValue = all.map { _ in false }
        }

        func look(at rows: [TableRow]) {
            lock.withLock {
                for row in rows {
                    for c in isInteger.indices where c < row.values.count {
                        switch row.values[c] {
                        case .null: continue
                        case .integer: isBoolean[c] = false; isDate[c] = false; isTimestamp[c] = false
                        case .real(let v):
                            isInteger[c] = false; isBoolean[c] = false; isDate[c] = false; isTimestamp[c] = false
                            if !v.isFinite { isReal[c] = false }
                        case .boolean: isInteger[c] = false; isReal[c] = false; isDate[c] = false; isTimestamp[c] = false
                        case .blob: isInteger[c] = false; isReal[c] = false; isBoolean[c] = false; isDate[c] = false; isTimestamp[c] = false
                        case .string(let s):
                            if s.isEmpty { continue }
                            if isInteger[c], Int64(s).map({ String($0) != s }) ?? true { isInteger[c] = false }
                            // Only decimals a Double gives back unchanged; 1.50 stays text.
                            if isReal[c], Double(s).map({ !$0.isFinite || (String($0) != s && Int64(s).map { String($0) != s } ?? true) }) ?? true { isReal[c] = false }
                            if isBoolean[c], s != "true" && s != "false" { isBoolean[c] = false }
                            if isDate[c] || isTimestamp[c] {
                                let u = Array(s.utf8)
                                func matches(_ pattern: String) -> Bool {
                                    u.count == pattern.utf8.count && zip(u, pattern.utf8).allSatisfy { $1 == 0x30 ? ($0 >= 0x30 && $0 <= 0x39) : $0 == $1 }
                                }
                                if !matches("0000-00-00") { isDate[c] = false }
                                if !matches("0000-00-00 00:00:00") { isTimestamp[c] = false }
                            }
                        }
                        hasValue[c] = true
                    }
                }
            }
        }

        var names: [String] {
            lock.withLock {
                isInteger.indices.map { c in
                    !hasValue[c] ? "VARCHAR" : isInteger[c] ? "BIGINT" : isReal[c] ? "DOUBLE" : isBoolean[c] ? "BOOLEAN"
                        : isDate[c] ? "DATE" : isTimestamp[c] ? "TIMESTAMP" : "VARCHAR"
                }
            }
        }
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
