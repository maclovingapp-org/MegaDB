import Foundation

// MARK: - Source & Format Identification

public enum DataSourceFormat: String, Sendable, Codable, CaseIterable {
    case csv
    case tsv
    case sqlite
    case duckdb
    case parquet
    case sqlDump
    case json
    case jsonl
    case xlsx

    public var displayName: String {
        switch self {
        case .csv: return "CSV"
        case .tsv: return "TSV"
        case .sqlite: return "SQLite"
        case .duckdb: return "DuckDB"
        case .parquet: return "Parquet"
        case .sqlDump: return "SQL Dump"
        case .json: return "JSON"
        case .jsonl: return "JSON Lines"
        case .xlsx: return "Excel"
        }
    }

    public var symbolName: String {
        switch self {
        case .csv, .tsv: return "tablecells"
        case .sqlite, .duckdb: return "cylinder.split.1x2"
        case .parquet: return "square.stack.3d.up"
        case .sqlDump: return "doc.text"
        case .json, .jsonl: return "curlybraces"
        case .xlsx: return "doc.richtext"
        }
    }

    public static func detect(url: URL) -> DataSourceFormat {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "csv", "psv", "txt", "dat":
            return .csv
        case "tsv", "tab":
            return .tsv
        case "sqlite", "sqlite3", "db", "db3", "s3db":
            return .sqlite
        case "duckdb", "ddb":
            return .duckdb
        case "parquet", "pq":
            return .parquet
        case "sql":
            return .sqlDump
        case "json":
            return .json
        case "jsonl", "ndjson":
            return .jsonl
        case "xlsx":
            return .xlsx
        default:
            return .csv
        }
    }
}

// MARK: - Column & Value Types

public enum ColumnDataType: String, Sendable, Codable, Hashable {
    case text
    case integer
    case real
    case boolean
    case date
    case json
    case blob
    case unknown

    public var badgeText: String {
        switch self {
        case .text: return "TEXT"
        case .integer: return "INT"
        case .real: return "REAL"
        case .boolean: return "BOOL"
        case .date: return "DATE"
        case .json: return "JSON"
        case .blob: return "BLOB"
        case .unknown: return "ANY"
        }
    }

    public var symbolName: String {
        switch self {
        case .text: return "textformat"
        case .integer, .real: return "number"
        case .boolean: return "checkmark.circle"
        case .date: return "calendar"
        case .json: return "curlybraces"
        case .blob: return "doc.zipper"
        case .unknown: return "questionmark.circle"
        }
    }
}

public struct ColumnDescriptor: Identifiable, Sendable, Hashable {
    public let id: String
    public let index: Int
    public let name: String
    public let declaredType: String
    public let inferredType: ColumnDataType
    public let isPrimaryKey: Bool
    public let isNullable: Bool

    public init(
        index: Int,
        name: String,
        declaredType: String = "",
        inferredType: ColumnDataType = .text,
        isPrimaryKey: Bool = false,
        isNullable: Bool = true
    ) {
        self.id = "\(index):\(name)"
        self.index = index
        self.name = name
        self.declaredType = declaredType
        self.inferredType = inferredType
        self.isPrimaryKey = isPrimaryKey
        self.isNullable = isNullable
    }

    public var effectiveTypeLabel: String {
        declaredType.isEmpty ? inferredType.badgeText : declaredType.uppercased()
    }
}

public enum CellValue: Sendable, Hashable {
    case null
    case integer(Int64)
    case real(Double)
    case boolean(Bool)
    case string(String)
    case blob(Data)

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    public var displayText: String {
        switch self {
        case .null:
            return "NULL"
        case .integer(let v):
            return String(v)
        case .real(let v):
            if v.isNaN { return "NaN" }
            if v.isInfinite { return v > 0 ? "∞" : "-∞" }
            return String(v)
        case .boolean(let v):
            return v ? "true" : "false"
        case .string(let s):
            return s
        case .blob(let d):
            return "<BLOB \(ByteCountFormatter.string(fromByteCount: Int64(d.count), countStyle: .file))>"
        }
    }

    public var rawStringValue: String {
        switch self {
        case .null: return ""
        case .integer(let v): return String(v)
        case .real(let v): return String(v)
        case .boolean(let v): return v ? "true" : "false"
        case .string(let s): return s
        case .blob(let d): return d.base64EncodedString()
        }
    }

    /// Single-line compact preview for fast NSTableView rendering.
    public var tableCellPreview: String {
        switch self {
        case .null:
            return "NULL"
        case .string(let s):
            if s.count <= 256 && !s.contains("\n") && !s.contains("\r") {
                return s
            }
            let prefix = s.prefix(256)
            return prefix
                .replacingOccurrences(of: "\r\n", with: " ↵ ")
                .replacingOccurrences(of: "\n", with: " ↵ ")
                .replacingOccurrences(of: "\r", with: " ↵ ") + (s.count > 256 ? "…" : "")
        default:
            return displayText
        }
    }

    public var byteLength: Int {
        switch self {
        case .null: return 0
        case .integer: return 8
        case .real: return 8
        case .boolean: return 1
        case .string(let s): return s.utf8.count
        case .blob(let d): return d.count
        }
    }

    public var typeLabel: String {
        switch self {
        case .null: return "NULL"
        case .integer: return "INTEGER"
        case .real: return "REAL"
        case .boolean: return "BOOLEAN"
        case .string(let s):
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if (trimmed.hasPrefix("{") && trimmed.hasSuffix("}")) ||
                (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")) {
                return "JSON / TEXT"
            }
            return "TEXT"
        case .blob: return "BLOB"
        }
    }

    public func prettyFormattedJSON() -> String? {
        guard case .string(let s) = self else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (trimmed.hasPrefix("{") && trimmed.hasSuffix("}")) ||
              (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")),
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let result = String(data: pretty, encoding: .utf8) else {
            return nil
        }
        return result
    }

    public static func compare(_ lhs: CellValue, _ rhs: CellValue) -> ComparisonResult {
        switch (lhs, rhs) {
        case (.null, .null): return .orderedSame
        case (.null, _): return .orderedAscending
        case (_, .null): return .orderedDescending
        case (.integer(let a), .integer(let b)):
            return a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
        case (.real(let a), .real(let b)):
            return a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
        case (.integer(let a), .real(let b)):
            let da = Double(a)
            return da == b ? .orderedSame : (da < b ? .orderedAscending : .orderedDescending)
        case (.real(let a), .integer(let b)):
            let db = Double(b)
            return a == db ? .orderedSame : (a < db ? .orderedAscending : .orderedDescending)
        case (.boolean(let a), .boolean(let b)):
            return a == b ? .orderedSame : (!a && b ? .orderedAscending : .orderedDescending)
        default:
            return lhs.rawStringValue.localizedStandardCompare(rhs.rawStringValue)
        }
    }
}

public struct TableRow: Sendable, Hashable {
    public let rowIndex: Int
    /// Database primary key or SQLite rowid when editing is supported.
    public let recordID: String?
    public let values: [CellValue]

    public init(rowIndex: Int, recordID: String? = nil, values: [CellValue]) {
        self.rowIndex = rowIndex
        self.recordID = recordID
        self.values = values
    }
}

// MARK: - Querying, Sorting, Filtering

public struct TableSort: Sendable, Hashable {
    public let columnIndex: Int
    public let columnName: String
    public let ascending: Bool

    public init(columnIndex: Int, columnName: String, ascending: Bool) {
        self.columnIndex = columnIndex
        self.columnName = columnName
        self.ascending = ascending
    }
}

public enum FilterOperator: String, Sendable, Codable, CaseIterable, Identifiable {
    case contains = "Contains"
    case notContains = "Does Not Contain"
    case equals = "Equals"
    case notEquals = "Does Not Equal"
    case startsWith = "Starts With"
    case endsWith = "Ends With"
    case greaterThan = ">"
    case greaterOrEqual = ">="
    case lessThan = "<"
    case lessOrEqual = "<="
    case isNull = "Is Empty / NULL"
    case isNotNull = "Is Not Empty"

    public var id: String { rawValue }

    public var requiresValue: Bool {
        self != .isNull && self != .isNotNull
    }
}

public struct FilterCondition: Identifiable, Sendable, Hashable {
    public let id: UUID
    public var columnIndex: Int
    public var columnName: String
    public var op: FilterOperator
    public var value: String
    public var isEnabled: Bool

    public init(
        id: UUID = UUID(),
        columnIndex: Int,
        columnName: String,
        op: FilterOperator = .contains,
        value: String = "",
        isEnabled: Bool = true
    ) {
        self.id = id
        self.columnIndex = columnIndex
        self.columnName = columnName
        self.op = op
        self.value = value
        self.isEnabled = isEnabled
    }

    public func matches(_ cell: CellValue) -> Bool {
        switch op {
        case .isNull:
            return cell.isNull || cell.rawStringValue.isEmpty
        case .isNotNull:
            return !cell.isNull && !cell.rawStringValue.isEmpty
        case .contains:
            return !cell.isNull && cell.rawStringValue.localizedCaseInsensitiveContains(value)
        case .notContains:
            return cell.isNull || !cell.rawStringValue.localizedCaseInsensitiveContains(value)
        case .equals:
            return !cell.isNull && cell.rawStringValue.caseInsensitiveCompare(value) == .orderedSame
        case .notEquals:
            return cell.isNull || cell.rawStringValue.caseInsensitiveCompare(value) != .orderedSame
        case .startsWith:
            return !cell.isNull && cell.rawStringValue.lowercased().hasPrefix(value.lowercased())
        case .endsWith:
            return !cell.isNull && cell.rawStringValue.lowercased().hasSuffix(value.lowercased())
        case .greaterThan, .greaterOrEqual, .lessThan, .lessOrEqual:
            guard !cell.isNull else { return false }
            if let numA = Double(cell.rawStringValue), let numB = Double(value) {
                switch op {
                case .greaterThan: return numA > numB
                case .greaterOrEqual: return numA >= numB
                case .lessThan: return numA < numB
                case .lessOrEqual: return numA <= numB
                default: return false
                }
            }
            let cmp = cell.rawStringValue.localizedStandardCompare(value)
            switch op {
            case .greaterThan: return cmp == .orderedDescending
            case .greaterOrEqual: return cmp == .orderedDescending || cmp == .orderedSame
            case .lessThan: return cmp == .orderedAscending
            case .lessOrEqual: return cmp == .orderedAscending || cmp == .orderedSame
            default: return false
            }
        }
    }
}

public struct TableQueryState: Sendable, Hashable {
    public var searchText: String
    public var filters: [FilterCondition]
    public var sort: TableSort?

    public init(searchText: String = "", filters: [FilterCondition] = [], sort: TableSort? = nil) {
        self.searchText = searchText
        self.filters = filters
        self.sort = sort
    }

    public var activeFilters: [FilterCondition] {
        filters.filter { $0.isEnabled && (!$0.op.requiresValue || !$0.value.isEmpty) }
    }

    public var isFiltered: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !activeFilters.isEmpty
    }
}

// MARK: - CSV Parse Options

public enum TextEncodingOption: String, Sendable, Codable, CaseIterable, Identifiable {
    case utf8 = "UTF-8"
    case utf16LittleEndian = "UTF-16 LE"
    case utf16BigEndian = "UTF-16 BE"
    case isoLatin1 = "ISO Latin 1"
    case windowsCP1252 = "Windows-1252"
    case macOSRoman = "Mac OS Roman"

    public var id: String { rawValue }

    public var stringEncoding: String.Encoding {
        switch self {
        case .utf8: return .utf8
        case .utf16LittleEndian: return .utf16LittleEndian
        case .utf16BigEndian: return .utf16BigEndian
        case .isoLatin1: return .isoLatin1
        case .windowsCP1252: return .windowsCP1252
        case .macOSRoman: return .macOSRoman
        }
    }
}

public struct CSVParseOptions: Sendable, Hashable, Codable {
    public var delimiter: UInt8
    public var quote: UInt8
    public var hasHeaderRow: Bool
    public var encoding: TextEncodingOption

    public init(
        delimiter: UInt8 = UInt8(ascii: ","),
        quote: UInt8 = UInt8(ascii: "\""),
        hasHeaderRow: Bool = true,
        encoding: TextEncodingOption = .utf8
    ) {
        self.delimiter = delimiter
        self.quote = quote
        self.hasHeaderRow = hasHeaderRow
        self.encoding = encoding
    }

    public var delimiterLabel: String {
        switch delimiter {
        case UInt8(ascii: ","): return "Comma (,)"
        case UInt8(ascii: "\t"): return "Tab (\\t)"
        case UInt8(ascii: ";"): return "Semicolon (;)"
        case UInt8(ascii: "|"): return "Pipe (|)"
        default:
            return String(UnicodeScalar(delimiter))
        }
    }

    public var shortDelimiterBadge: String {
        switch delimiter {
        case UInt8(ascii: ","): return "CSV"
        case UInt8(ascii: "\t"): return "TSV"
        case UInt8(ascii: ";"): return "Semi (;)"
        case UInt8(ascii: "|"): return "Pipe (|)"
        default: return String(UnicodeScalar(delimiter))
        }
    }
}

// MARK: - Indexing Progress & Column Statistics

public struct IndexingProgress: Sendable, Hashable {
    public let indexedBytes: UInt64
    public let totalBytes: UInt64
    public let indexedRows: Int
    public let isComplete: Bool
    public let wasCancelled: Bool
    public let statusMessage: String

    public init(
        indexedBytes: UInt64,
        totalBytes: UInt64,
        indexedRows: Int,
        isComplete: Bool,
        wasCancelled: Bool = false,
        statusMessage: String = ""
    ) {
        self.indexedBytes = indexedBytes
        self.totalBytes = totalBytes
        self.indexedRows = indexedRows
        self.isComplete = isComplete
        self.wasCancelled = wasCancelled
        self.statusMessage = statusMessage
    }

    public var fractionCompleted: Double {
        guard totalBytes > 0 else { return isComplete ? 1.0 : 0.0 }
        return min(1.0, max(0.0, Double(indexedBytes) / Double(totalBytes)))
    }
}

public struct ColumnValueFrequency: Sendable, Hashable, Identifiable {
    public var id: String { value }
    public let value: String
    public let count: Int

    public init(value: String, count: Int) {
        self.value = value
        self.count = count
    }
}

public struct ColumnStatistics: Sendable, Hashable {
    public let columnName: String
    public let sampleSize: Int
    public let isExact: Bool
    public let nonNullCount: Int
    public let nullCount: Int
    public let distinctCount: Int
    public let minValue: String?
    public let maxValue: String?
    public let averageNumeric: Double?
    public let topValues: [ColumnValueFrequency]

    public init(
        columnName: String,
        sampleSize: Int,
        isExact: Bool,
        nonNullCount: Int,
        nullCount: Int,
        distinctCount: Int,
        minValue: String?,
        maxValue: String?,
        averageNumeric: Double?,
        topValues: [ColumnValueFrequency]
    ) {
        self.columnName = columnName
        self.sampleSize = sampleSize
        self.isExact = isExact
        self.nonNullCount = nonNullCount
        self.nullCount = nullCount
        self.distinctCount = distinctCount
        self.minValue = minValue
        self.maxValue = maxValue
        self.averageNumeric = averageNumeric
        self.topValues = topValues
    }

    public var nullPercentage: Double {
        guard sampleSize > 0 else { return 0 }
        return (Double(nullCount) / Double(sampleSize)) * 100.0
    }
}

// MARK: - SQL Execution Result

public struct SQLQueryResult: Sendable {
    public let columns: [ColumnDescriptor]
    public let rows: [TableRow]
    public let totalRowCount: Int
    public let elapsedSeconds: Double
    public let affectedRows: Int?
    public let message: String?

    public init(
        columns: [ColumnDescriptor],
        rows: [TableRow],
        totalRowCount: Int,
        elapsedSeconds: Double,
        affectedRows: Int? = nil,
        message: String? = nil
    ) {
        self.columns = columns
        self.rows = rows
        self.totalRowCount = totalRowCount
        self.elapsedSeconds = elapsedSeconds
        self.affectedRows = affectedRows
        self.message = message
    }
}

// MARK: - Table Reference & Engine Errors

public enum TableObjectKind: String, Sendable, Hashable {
    case table
    case view
    case file
    case sheet

    public var symbolName: String {
        switch self {
        case .table: return "tablecells"
        case .view: return "eye"
        case .file: return "doc.text"
        case .sheet: return "rectangle.grid.2x2"
        }
    }
}

public struct TableReference: Identifiable, Sendable, Hashable {
    public let id: String
    public let schema: String?
    public let name: String
    public let kind: TableObjectKind
    public let estimatedRowCount: Int?

    public init(
        schema: String? = nil,
        name: String,
        kind: TableObjectKind = .table,
        estimatedRowCount: Int? = nil
    ) {
        self.id = schema.map { "\($0).\(name)" } ?? name
        self.schema = schema
        self.name = name
        self.kind = kind
        self.estimatedRowCount = estimatedRowCount
    }

    public var displayName: String {
        if let schema, !schema.isEmpty, schema != "main" {
            return "\(schema).\(name)"
        }
        return name
    }
}

public struct CellCoordinate: Sendable, Hashable {
    public let rowIndex: Int
    public let columnIndex: Int

    public init(rowIndex: Int, columnIndex: Int) {
        self.rowIndex = rowIndex
        self.columnIndex = columnIndex
    }
}

public enum MegaDBError: LocalizedError, Sendable {
    case fileNotFound(URL)
    case fileOpenFailed(URL, Int32)
    case unsupportedFormat(String)
    case sqliteError(String)
    case duckdbError(String)
    case sqlDumpError(String)
    case xlsxError(String)
    case readOnlySource(String)
    case editFailed(String)
    case exportFailed(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let url):
            return "The file “\(url.lastPathComponent)” could not be found."
        case .fileOpenFailed(let url, let code):
            return "Unable to open “\(url.lastPathComponent)” (POSIX error \(code))."
        case .unsupportedFormat(let msg):
            return "Unsupported format: \(msg)"
        case .sqliteError(let msg):
            return "SQLite error: \(msg)"
        case .duckdbError(let msg):
            return "DuckDB error: \(msg)"
        case .sqlDumpError(let msg):
            return "SQL dump error: \(msg)"
        case .xlsxError(let msg):
            return "Excel workbook error: \(msg)"
        case .readOnlySource(let msg):
            return "This source is read-only: \(msg)"
        case .editFailed(let msg):
            return "Could not save edit: \(msg)"
        case .exportFailed(let msg):
            return "Export failed: \(msg)"
        case .cancelled:
            return "Operation was cancelled."
        }
    }
}

// MARK: - Type Inference Helper

public enum TypeInference {
    public static func inferColumnTypes(sampleRows: [[CellValue]], columnCount: Int) -> [ColumnDataType] {
        guard columnCount > 0 else { return [] }
        var types = Array(repeating: ColumnDataType.unknown, count: columnCount)

        for col in 0..<columnCount {
            var sawInt = false
            var sawReal = false
            var sawBool = false
            var sawDate = false
            var sawJSON = false
            var sawText = false

            for row in sampleRows where col < row.count {
                let cell = row[col]
                switch cell {
                case .null:
                    continue
                case .integer:
                    sawInt = true
                case .real:
                    sawReal = true
                case .boolean:
                    sawBool = true
                case .blob:
                    types[col] = .blob
                    sawText = true
                case .string(let s):
                    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty { continue }
                    let lower = trimmed.lowercased()
                    if lower == "true" || lower == "false" {
                        sawBool = true
                    } else if Int64(trimmed) != nil {
                        sawInt = true
                    } else if Double(trimmed) != nil {
                        sawReal = true
                    } else if (trimmed.hasPrefix("{") && trimmed.hasSuffix("}")) ||
                                (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")) {
                        sawJSON = true
                    } else if looksLikeISODate(trimmed) {
                        sawDate = true
                    } else {
                        sawText = true
                    }
                }
            }

            if types[col] == .blob {
                continue
            } else if sawText {
                types[col] = .text
            } else if sawJSON && !sawInt && !sawReal && !sawBool {
                types[col] = .json
            } else if sawDate && !sawInt && !sawReal && !sawBool {
                types[col] = .date
            } else if sawReal && !sawBool && !sawDate && !sawJSON {
                types[col] = .real
            } else if sawInt && !sawBool && !sawDate && !sawJSON {
                types[col] = .integer
            } else if sawBool && !sawInt && !sawReal && !sawDate && !sawJSON {
                types[col] = .boolean
            } else if sawInt || sawReal || sawBool || sawDate || sawJSON {
                types[col] = .text
            } else {
                types[col] = .text
            }
        }
        return types
    }

    private static func looksLikeISODate(_ s: String) -> Bool {
        // Quick heuristic: YYYY-MM-DD or YYYY-MM-DDTHH:MM:SS
        guard s.count >= 10, s.count <= 32 else { return false }
        let bytes = Array(s.utf8)
        guard bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-") else { return false }
        return bytes[0...3].allSatisfy { $0 >= 48 && $0 <= 57 }
            && bytes[5...6].allSatisfy { $0 >= 48 && $0 <= 57 }
            && bytes[8...9].allSatisfy { $0 >= 48 && $0 <= 57 }
    }
}
