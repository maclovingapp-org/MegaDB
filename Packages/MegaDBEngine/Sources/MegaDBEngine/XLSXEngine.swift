import Foundation
import zlib

/// Native OpenXML `.xlsx` workbook reader using minimal ZIP central-directory + zlib deflate + Foundation `XMLParser`.
/// Lists every worksheet as a browsable table with zero external dependencies.
public actor XLSXEngine {
    public struct SheetData: Sendable {
        public let name: String
        public let columns: [ColumnDescriptor]
        public let rows: [[CellValue]]
    }

    public let url: URL
    public private(set) var sheets: [SheetData] = []
    private var lastMatches: (sheet: String, query: TableQueryState, rows: [Int])?

    public init(url: URL) throws {
        self.url = url
        let archiveData = try Data(contentsOf: url, options: .mappedIfSafe)
        let entries = try MinimalZipReader.extractEntries(from: archiveData)

        let sharedStrings: [String]
        if let sstData = entries["xl/sharedStrings.xml"] {
            sharedStrings = SharedStringsXMLParser.parse(sstData)
        } else {
            sharedStrings = []
        }

        let workbookSheets: [(name: String, relID: String)]
        if let wbData = entries["xl/workbook.xml"] {
            workbookSheets = WorkbookXMLParser.parse(wbData)
        } else {
            workbookSheets = []
        }

        let relsMap: [String: String]
        if let relsData = entries["xl/_rels/workbook.xml.rels"] {
            relsMap = WorkbookRelsXMLParser.parse(relsData)
        } else {
            relsMap = [:]
        }

        var loadedSheets: [SheetData] = []
        for (idx, sheetInfo) in workbookSheets.enumerated() {
            let target = relsMap[sheetInfo.relID] ?? "worksheets/sheet\(idx + 1).xml"
            let normalizedPath: String
            if target.hasPrefix("/") {
                normalizedPath = String(target.dropFirst())
            } else if target.hasPrefix("xl/") {
                normalizedPath = target
            } else {
                normalizedPath = "xl/\(target)"
            }
            guard let sheetXML = entries[normalizedPath] else { continue }
            let rawGrid = WorksheetXMLParser.parse(sheetXML, sharedStrings: sharedStrings)
            let sheet = Self.buildSheetData(name: sheetInfo.name, grid: rawGrid)
            loadedSheets.append(sheet)
        }

        if loadedSheets.isEmpty {
            // Fallback: pick any xl/worksheets/sheet*.xml
            let fallbackKeys = entries.keys.filter { $0.hasPrefix("xl/worksheets/sheet") && $0.hasSuffix(".xml") }.sorted()
            for (i, key) in fallbackKeys.enumerated() {
                if let sheetXML = entries[key] {
                    let rawGrid = WorksheetXMLParser.parse(sheetXML, sharedStrings: sharedStrings)
                    loadedSheets.append(Self.buildSheetData(name: "Sheet \(i + 1)", grid: rawGrid))
                }
            }
        }

        self.sheets = loadedSheets
    }

    public func listTables() -> [TableReference] {
        sheets.map { TableReference(schema: nil, name: $0.name, kind: .sheet, estimatedRowCount: $0.rows.count) }
    }

    public func sheet(named name: String) -> SheetData? {
        sheets.first { $0.name == name } ?? sheets.first
    }

    public func rowCount(sheetName: String, query: TableQueryState) -> Int {
        matches(sheetName: sheetName, query: query)?.count ?? sheet(named: sheetName)?.rows.count ?? 0
    }

    public func fetchRows(sheetName: String, query: TableQueryState, range: Range<Int>? = nil) -> [TableRow] {
        guard let s = sheet(named: sheetName) else { return [] }
        let order = matches(sheetName: sheetName, query: query)
        let wanted = (range ?? 0..<Int.max).clamped(to: 0..<(order?.count ?? s.rows.count))
        return wanted.map { display in
            let index = order?[display] ?? display
            return TableRow(rowIndex: display, recordID: String(index), values: s.rows[index])
        }
    }

    /// The rows a search, filter or sort leaves, worked out once and kept for the next page. Nil means all of them.
    private func matches(sheetName: String, query: TableQueryState) -> [Int]? {
        guard query.isFiltered || query.sort != nil, let s = sheet(named: sheetName) else { return nil }
        if let last = lastMatches, last.sheet == s.name, last.query == query { return last.rows }
        let search = query.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeFilters = query.activeFilters
        var rows = s.rows.indices.filter { index in
            let row = s.rows[index]
            if !search.isEmpty, !row.contains(where: { !$0.isNull && $0.rawStringValue.localizedCaseInsensitiveContains(search) }) { return false }
            return activeFilters.allSatisfy { $0.matches($0.columnIndex < row.count ? row[$0.columnIndex] : .null) }
        }
        if let sort = query.sort {
            var keyed = rows.map { (row: $0, key: SortKey(sort.columnIndex < s.rows[$0].count ? s.rows[$0][sort.columnIndex] : .null)) }
            SortKey.sort(&keyed, ascending: sort.ascending)
            rows = keyed.map(\.row)
        }
        lastMatches = (s.name, query, rows)
        return rows
    }

    public func computeColumnStatistics(sheetName: String, columnIndex: Int) -> ColumnStatistics {
        guard let s = sheet(named: sheetName) else {
            return ColumnStatistics(columnName: "Column", sampleSize: 0, isExact: true, nonNullCount: 0, nullCount: 0, distinctCount: 0, minValue: nil, maxValue: nil, averageNumeric: nil, topValues: [])
        }
        let colName = columnIndex < s.columns.count ? s.columns[columnIndex].name : "Column \(columnIndex + 1)"
        var nonNull = 0, nullCount = 0
        var freq: [String: Int] = [:]
        var minStr: String?, maxStr: String?
        var sum = 0.0, numCount = 0
        for row in s.rows {
            let cell = columnIndex < row.count ? row[columnIndex] : .null
            if cell.isNull || cell.rawStringValue.isEmpty {
                nullCount += 1
            } else {
                nonNull += 1
                let val = cell.rawStringValue
                freq[val, default: 0] += 1
                if let d = Double(val) { sum += d; numCount += 1 }
                if minStr == nil || val.localizedStandardCompare(minStr!) == .orderedAscending { minStr = val }
                if maxStr == nil || val.localizedStandardCompare(maxStr!) == .orderedDescending { maxStr = val }
            }
        }
        let top = freq.sorted { $0.value > $1.value }.prefix(8).map { ColumnValueFrequency(value: $0.key, count: $0.value) }
        return ColumnStatistics(
            columnName: colName, sampleSize: s.rows.count, isExact: true,
            nonNullCount: nonNull, nullCount: nullCount, distinctCount: freq.count,
            minValue: minStr, maxValue: maxStr, averageNumeric: numCount > 0 ? sum / Double(numCount) : nil,
            topValues: top
        )
    }

    private static func buildSheetData(name: String, grid: [[CellValue]]) -> SheetData {
        guard !grid.isEmpty else {
            return SheetData(name: name, columns: [], rows: [])
        }
        let maxCols = grid.map(\.count).max() ?? 0
        let firstRow = grid[0]
        let hasHeader = firstRow.allSatisfy { cell in
            if case .string = cell { return true }
            return cell.isNull
        } && grid.count > 1

        let headerNames: [String]
        let dataRows: [[CellValue]]
        if hasHeader {
            headerNames = (0..<maxCols).map { idx in
                if idx < firstRow.count && !firstRow[idx].rawStringValue.isEmpty {
                    return firstRow[idx].rawStringValue
                }
                return "Column \(idx + 1)"
            }
            // Short rows stay short: filling them out would multiply one far-right cell by every row.
            dataRows = Array(grid.dropFirst())
        } else {
            headerNames = (0..<maxCols).map { "Column \($0 + 1)" }
            dataRows = grid
        }

        let types = TypeInference.inferColumnTypes(sampleRows: Array(dataRows.prefix(128)), columnCount: maxCols)
        let columns = (0..<maxCols).map { idx in
            ColumnDescriptor(index: idx, name: headerNames[idx], inferredType: types[idx])
        }
        return SheetData(name: name, columns: columns, rows: dataRows)
    }
}

// MARK: - Minimal ZIP Reader (Store + Raw Deflate via zlib)

private enum MinimalZipReader {
    /// Most a workbook may unpack to. A small file can claim, or hold, far more.
    static let maxUnpackedBytes = 4 << 30

    /// Unpacks the parts this reader uses: the workbook, its text and its sheets, not pictures and the rest.
    static func extractEntries(from data: Data) throws -> [String: Data] {
        let bytes = Array(data)
        var budget = maxUnpackedBytes
        guard bytes.count >= 22 else { throw MegaDBError.xlsxError("Not a valid ZIP archive.") }

        // Locate End of Central Directory (0x06054b50)
        let searchFloor = max(0, bytes.count - 65557)
        var eocdOffset: Int?
        var i = bytes.count - 22
        while i >= searchFloor {
            if bytes[i] == 0x50 && bytes[i + 1] == 0x4B && bytes[i + 2] == 0x05 && bytes[i + 3] == 0x06 {
                eocdOffset = i
                break
            }
            i -= 1
        }
        guard let eocd = eocdOffset else { throw MegaDBError.xlsxError("Missing ZIP central directory.") }

        let totalEntries = Int(readU16(bytes, eocd + 10))
        let cdOffset = Int(readU32(bytes, eocd + 16))
        var cursor = cdOffset
        var entries: [String: Data] = [:]

        for _ in 0..<totalEntries {
            guard cursor + 46 <= bytes.count,
                  bytes[cursor] == 0x50, bytes[cursor + 1] == 0x4B,
                  bytes[cursor + 2] == 0x01, bytes[cursor + 3] == 0x02 else {
                break
            }
            let compression = readU16(bytes, cursor + 10)
            let compSize = Int(readU32(bytes, cursor + 20))
            let uncompSize = Int(readU32(bytes, cursor + 24))
            let nameLen = Int(readU16(bytes, cursor + 28))
            let extraLen = Int(readU16(bytes, cursor + 30))
            let commentLen = Int(readU16(bytes, cursor + 32))
            let localHeaderOffset = Int(readU32(bytes, cursor + 42))

            let nameStart = cursor + 46
            guard nameStart + nameLen <= bytes.count else { break }
            let name = String(decoding: bytes[nameStart..<(nameStart + nameLen)], as: UTF8.self)
            cursor = nameStart + nameLen + extraLen + commentLen
            guard name.hasPrefix("xl/"), name.hasSuffix(".xml") || name.hasSuffix(".rels") else { continue }

            // Read local file header to find payload start
            guard localHeaderOffset + 30 <= bytes.count else { continue }
            let lNameLen = Int(readU16(bytes, localHeaderOffset + 26))
            let lExtraLen = Int(readU16(bytes, localHeaderOffset + 28))
            let payloadStart = localHeaderOffset + 30 + lNameLen + lExtraLen
            guard payloadStart + compSize <= bytes.count else { continue }

            let payload = Data(bytes[payloadStart..<(payloadStart + compSize)])
            if compression == 0 {
                entries[name] = payload
            } else if compression == 8 {
                // Deflate can't shrink data more than about 1,032 times, so a larger claim is false.
                let expected = min(uncompSize, compSize * 1032 + 1024)
                if let inflated = try inflateRawDeflate(payload, expectedSize: expected, limit: budget) {
                    budget -= inflated.count
                    entries[name] = inflated
                }
            }
        }
        return entries
    }

    private static func readU16(_ b: [UInt8], _ o: Int) -> UInt16 {
        UInt16(b[o]) | (UInt16(b[o + 1]) << 8)
    }

    private static func readU32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | (UInt32(b[o + 1]) << 8) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24)
    }

    private static func inflateRawDeflate(_ compressed: Data, expectedSize: Int, limit: Int) throws -> Data? {
        var stream = z_stream()
        let initStatus = inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else { return nil }
        defer { inflateEnd(&stream) }

        var output = Data(count: min(max(expectedSize, 4096), max(limit, 4096)))
        var status: Int32 = Z_OK
        var tooLarge = false

        compressed.withUnsafeBytes { inPtr in
            guard let inBase = inPtr.baseAddress?.assumingMemoryBound(to: Bytef.self) else { return }
            stream.next_in = UnsafeMutablePointer(mutating: inBase)
            stream.avail_in = uInt(compressed.count)

            repeat {
                if Int(stream.total_out) >= output.count {
                    if output.count >= limit { tooLarge = true; return }
                    output.count = min(output.count * 2, limit)
                }
                // zlib counts what it is given in 32 bits.
                let outCount = min(output.count, Int(stream.total_out) + Int(uInt.max))
                output.withUnsafeMutableBytes { outPtr in
                    guard let outBase = outPtr.baseAddress?.assumingMemoryBound(to: Bytef.self) else { return }
                    stream.next_out = outBase.advanced(by: Int(stream.total_out))
                    stream.avail_out = uInt(outCount - Int(stream.total_out))
                    status = inflate(&stream, Z_NO_FLUSH)
                }
            } while status == Z_OK
        }

        if tooLarge { throw MegaDBError.xlsxError("The workbook unpacks to more than 4 GB, which is too large to open.") }
        guard status == Z_STREAM_END || status == Z_OK else { return nil }
        output.count = Int(stream.total_out)
        return output
    }
}

// MARK: - OpenXML Parsers

private final class SharedStringsXMLParser: NSObject, XMLParserDelegate {
    private var strings: [String] = []
    private var currentString = ""
    private var inT = false
    /// Inside a reading hint (furigana), which isn't part of the cell's text.
    private var inPhonetic = false

    static func parse(_ data: Data) -> [String] {
        let handler = SharedStringsXMLParser()
        let parser = XMLParser(data: data)
        parser.delegate = handler
        parser.parse()
        return handler.strings
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
        if elementName == "si" { currentString = "" }
        else if elementName == "rPh" { inPhonetic = true }
        else if elementName == "t" { inT = !inPhonetic }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inT { currentString.append(string) }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if elementName == "t" { inT = false }
        else if elementName == "rPh" { inPhonetic = false }
        else if elementName == "si" { strings.append(currentString) }
    }
}

private final class WorkbookXMLParser: NSObject, XMLParserDelegate {
    private var sheets: [(String, String)] = []

    static func parse(_ data: Data) -> [(name: String, relID: String)] {
        let handler = WorkbookXMLParser()
        let parser = XMLParser(data: data)
        parser.delegate = handler
        parser.parse()
        return handler.sheets
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
        if elementName == "sheet", let name = attributes["name"] {
            let relID = attributes["r:id"] ?? attributes["id"] ?? ""
            sheets.append((name, relID))
        }
    }
}

private final class WorkbookRelsXMLParser: NSObject, XMLParserDelegate {
    private var map: [String: String] = [:]

    static func parse(_ data: Data) -> [String: String] {
        let handler = WorkbookRelsXMLParser()
        let parser = XMLParser(data: data)
        parser.delegate = handler
        parser.parse()
        return handler.map
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
        if elementName == "Relationship", let id = attributes["Id"], let target = attributes["Target"] {
            map[id] = target
        }
    }
}

private final class WorksheetXMLParser: NSObject, XMLParserDelegate {
    private let sharedStrings: [String]
    private var rows: [[CellValue]] = []
    private var currentRow: [Int: CellValue] = [:]
    private var currentColIndex = 0
    private var currentCellType = ""
    private var currentValue = ""
    private var capturingValue = false
    private var inPhonetic = false

    init(sharedStrings: [String]) {
        self.sharedStrings = sharedStrings
    }

    static func parse(_ data: Data, sharedStrings: [String]) -> [[CellValue]] {
        let handler = WorksheetXMLParser(sharedStrings: sharedStrings)
        let parser = XMLParser(data: data)
        parser.delegate = handler
        parser.parse()
        return handler.rows
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
        if elementName == "row" {
            currentRow.removeAll(keepingCapacity: true)
            currentColIndex = 0
        } else if elementName == "c" {
            if let ref = attributes["r"] {
                currentColIndex = Self.columnIndex(fromRef: ref)
            }
            currentCellType = attributes["t"] ?? ""
            currentValue = ""
        } else if elementName == "rPh" {
            inPhonetic = true
        } else if elementName == "v" || elementName == "t" {
            capturingValue = !inPhonetic
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if capturingValue { currentValue.append(string) }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if elementName == "v" || elementName == "t" {
            capturingValue = false
        } else if elementName == "rPh" {
            inPhonetic = false
        } else if elementName == "c" {
            let cell: CellValue
            switch currentCellType {
            case "s":
                if let idx = Int(currentValue.trimmingCharacters(in: .whitespaces)), idx >= 0, idx < sharedStrings.count {
                    cell = .string(sharedStrings[idx])
                } else {
                    cell = .null
                }
            case "b":
                cell = .boolean(currentValue.trimmingCharacters(in: .whitespaces) == "1")
            case "inlineStr", "str", "e":
                cell = currentValue.isEmpty ? .null : .string(currentValue)
            default:
                let trimmed = currentValue.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { cell = .null }
                else if let i = Int64(trimmed) { cell = .integer(i) }
                else if let d = Double(trimmed) { cell = .real(d) }
                else { cell = .string(trimmed) }
            }
            if currentColIndex < Self.maxColumns { currentRow[currentColIndex] = cell }
            currentColIndex += 1
        } else if elementName == "row" {
            guard let maxCol = currentRow.keys.max() else { return }
            var dense = Array(repeating: CellValue.null, count: maxCol + 1)
            for (c, v) in currentRow { dense[c] = v }
            rows.append(dense)
        }
    }

    /// Excel's own limit (column XFD). A cell beyond it isn't from a real sheet and would only take memory.
    private static let maxColumns = 16_384

    private static func columnIndex(fromRef ref: String) -> Int {
        var result = 0
        for ch in ref.utf8 {
            if ch >= 65 && ch <= 90 {
                result = result * 26 + Int(ch - 64)
            } else if ch >= 97 && ch <= 122 {
                result = result * 26 + Int(ch - 96)
            } else {
                break
            }
            if result > maxColumns { return maxColumns }
        }
        return max(0, result - 1)
    }
}
