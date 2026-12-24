import Darwin
import Foundation

/// High-performance reader for JSON Lines (`.jsonl` / `.ndjson`, scaling to multi-GB via sparse checkpoints)
/// and standard `.json` arrays/objects.
public actor JSONDataEngine {
    public static let checkpointStride = 1024
    private static let scanBufferSize = 4 * 1024 * 1024

    public let url: URL
    public let isJSONLines: Bool
    public private(set) var fileSize: UInt64 = 0
    public private(set) var columns: [ColumnDescriptor] = []
    public private(set) var indexedRowCount: Int = 0
    public private(set) var isFullyIndexed: Bool = false

    private var fd: Int32 = -1
    private var checkpoints: [UInt64] = []
    private var inMemoryRows: [[CellValue]]?
    /// Rows of the current search, filter or sort: byte offsets for JSON Lines, indexes for a JSON file.
    private var matchedRows: [UInt64]?
    /// The last query asked to sort more rows than fit in memory, and nothing was sorted.
    public private(set) var isSortTooLarge = false
    /// The lines of recently read stretches of `checkpointStride` rows, by checkpoint.
    private var blocks: [(checkpoint: Int, lines: [Data])] = []
    private static let maxLineBytes = 1 << 30

    public init(url: URL) throws {
        self.url = url
        let ext = url.pathExtension.lowercased()
        self.isJSONLines = (ext == "jsonl" || ext == "ndjson")

        let descriptor = Darwin.open(url.path, O_RDONLY)
        guard descriptor >= 0 else { throw MegaDBError.fileOpenFailed(url, errno) }
        var st = stat()
        guard fstat(descriptor, &st) == 0 else {
            let err = errno
            Darwin.close(descriptor)
            throw MegaDBError.fileOpenFailed(url, err)
        }
        self.fd = descriptor
        self.fileSize = UInt64(max(0, st.st_size))

        if isJSONLines {
            let boot = Self.computeBootstrapJSONL(fd: descriptor, fileSize: self.fileSize)
            self.columns = boot.columns
            self.checkpoints = boot.checkpoints
            self.indexedRowCount = boot.indexedRowCount
            self.isFullyIndexed = boot.isFullyIndexed
        } else {
            let boot = try Self.computeStandardJSON(url: url)
            self.columns = boot.columns
            self.inMemoryRows = boot.rows
            self.indexedRowCount = boot.rows.count
            self.isFullyIndexed = true
        }
    }

    deinit {
        if fd >= 0 {
            Darwin.close(fd)
        }
    }

    private static func computeBootstrapJSONL(
        fd: Int32,
        fileSize: UInt64
    ) -> (columns: [ColumnDescriptor], checkpoints: [UInt64], indexedRowCount: Int, isFullyIndexed: Bool) {
        var probeLen = Int(min(UInt64(512 * 1024), fileSize))
        var lines: [Data] = []
        while true {
            let probe = Self.preadData(fd: fd, offset: 0, length: probeLen)
            let isEOF = UInt64(probeLen) >= fileSize
            lines = Self.completeLines(in: probe, isEOF: isEOF, limit: Int.max).lines
            if !lines.isEmpty || isEOF || probeLen >= Self.maxLineBytes { break }
            probeLen = Int(min(UInt64(probeLen * 4), fileSize))
        }

        var orderedKeys: [String] = []
        var keySet: Set<String> = []
        var sampleMaps: [[String: Any]] = []

        for line in lines.prefix(100) {
            if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                sampleMaps.append(obj)
                for key in obj.keys.sorted() where !keySet.contains(key) {
                    keySet.insert(key)
                    orderedKeys.append(key)
                }
            }
        }

        if orderedKeys.isEmpty {
            orderedKeys = ["value"]
        }

        let sampleRows: [[CellValue]] = sampleMaps.map { map in
            orderedKeys.map { Self.convertJSONValue(map[$0]) }
        }
        let types = TypeInference.inferColumnTypes(sampleRows: sampleRows, columnCount: orderedKeys.count)
        let cols = orderedKeys.enumerated().map { idx, name in
            ColumnDescriptor(index: idx, name: name, inferredType: types[idx])
        }

        return (cols, fileSize > 0 ? [0] : [], lines.count, UInt64(probeLen) >= fileSize)
    }

    private static func computeStandardJSON(url: URL) throws -> (columns: [ColumnDescriptor], rows: [[CellValue]]) {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let root = try JSONSerialization.jsonObject(with: data)

        var objects: [[String: Any]] = []
        if let arr = root as? [[String: Any]] {
            objects = arr
        } else if let arr = root as? [Any] {
            objects = arr.map { ["value": $0] }
        } else if let dict = root as? [String: Any] {
            if let firstArray = dict.values.first(where: { $0 is [[String: Any]] }) as? [[String: Any]], dict.count == 1 {
                objects = firstArray
            } else {
                objects = [dict]
            }
        } else {
            objects = [["value": root]]
        }

        var orderedKeys: [String] = []
        var keySet: Set<String> = []
        for obj in objects {
            for key in obj.keys.sorted() where !keySet.contains(key) {
                keySet.insert(key)
                orderedKeys.append(key)
            }
        }
        if orderedKeys.isEmpty { orderedKeys = ["value"] }

        let rows: [[CellValue]] = objects.map { obj in
            orderedKeys.map { Self.convertJSONValue(obj[$0]) }
        }
        let types = TypeInference.inferColumnTypes(sampleRows: Array(rows.prefix(128)), columnCount: orderedKeys.count)
        let cols = orderedKeys.enumerated().map { idx, name in
            ColumnDescriptor(index: idx, name: name, inferredType: types[idx])
        }
        return (cols, rows)
    }

    public func buildFullIndex(onProgress: @escaping @Sendable (IndexingProgress) -> Void) async {
        guard isJSONLines && !isFullyIndexed else {
            onProgress(IndexingProgress(indexedBytes: fileSize, totalBytes: fileSize, indexedRows: indexedRowCount, isComplete: true))
            return
        }

        var localCheckpoints: [UInt64] = fileSize > 0 ? [0] : []
        var buffer = [UInt8](repeating: 0, count: Self.scanBufferSize)
        var offset: UInt64 = 0
        var rowCount = 0
        var sawNonBlank = false
        var lastEmit = Date.distantPast
        var cancelled = false

        while offset < fileSize {
            if Task.isCancelled {
                cancelled = true
                break
            }
            let toRead = Int(min(UInt64(Self.scanBufferSize), fileSize - offset))
            let bytesRead: Int = buffer.withUnsafeMutableBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.pread(fd, base, toRead, off_t(offset))
            }
            if bytesRead <= 0 { break }

            for i in 0..<bytesRead {
                let b = buffer[i]
                if b == 0x0A {
                    if sawNonBlank {
                        rowCount += 1
                        sawNonBlank = false
                        let nextOff = offset + UInt64(i + 1)
                        if nextOff < fileSize && rowCount % Self.checkpointStride == 0 {
                            localCheckpoints.append(nextOff)
                        }
                    }
                } else if b != 0x0D && b != 0x20 && b != 0x09 {
                    sawNonBlank = true
                }
            }
            offset += UInt64(bytesRead)

            let now = Date()
            if now.timeIntervalSince(lastEmit) >= 0.12 {
                lastEmit = now
                self.checkpoints = localCheckpoints
                self.indexedRowCount = rowCount
                onProgress(IndexingProgress(indexedBytes: offset, totalBytes: fileSize, indexedRows: rowCount, isComplete: false))
                await Task.yield()
            }
        }
        if !cancelled && sawNonBlank { rowCount += 1 }
        self.checkpoints = localCheckpoints
        self.indexedRowCount = rowCount
        self.isFullyIndexed = !cancelled
        onProgress(IndexingProgress(indexedBytes: offset, totalBytes: fileSize, indexedRows: rowCount, isComplete: !cancelled, wasCancelled: cancelled))
    }

    public var effectiveTotalRowCount: Int {
        matchedRows?.count ?? indexedRowCount
    }

    public func fetchRow(at displayIndex: Int) -> TableRow? {
        guard displayIndex >= 0 else { return nil }
        if let matchedRows {
            guard displayIndex < matchedRows.count else { return nil }
            if let mem = inMemoryRows { return TableRow(rowIndex: displayIndex, values: mem[Int(matchedRows[displayIndex])]) }
            return readLine(at: matchedRows[displayIndex]).map { row(from: $0, displayIndex: displayIndex) }
        }
        if let mem = inMemoryRows {
            guard displayIndex < mem.count else { return nil }
            return TableRow(rowIndex: displayIndex, values: mem[displayIndex])
        }
        guard displayIndex < indexedRowCount else { return nil }
        let lines = block(displayIndex / Self.checkpointStride)
        let offset = displayIndex % Self.checkpointStride
        return offset < lines.count ? row(from: lines[offset], displayIndex: displayIndex) : nil
    }

    /// The rows from one checkpoint to the next, read once for all of them.
    private func block(_ checkpoint: Int) -> [Data] {
        guard checkpoint < checkpoints.count else { return [] }
        let expected = min(Self.checkpointStride, indexedRowCount - checkpoint * Self.checkpointStride)
        if let cached = blocks.first(where: { $0.checkpoint == checkpoint }), cached.lines.count >= expected { return cached.lines }
        blocks.removeAll { $0.checkpoint == checkpoint }
        var lines: [Data] = []
        forEachLine(from: checkpoints[checkpoint], limit: Self.checkpointStride) { line, _ in lines.append(line) }
        blocks.append((checkpoint, lines))
        if blocks.count > 4 { blocks.removeFirst() }
        return lines
    }

    private func readLine(at offset: UInt64) -> Data? {
        var result: Data?
        forEachLine(from: offset, limit: 1, window: 16 * 1024) { line, _ in result = line }
        return result
    }

    /// Calls `body` with each line that isn't blank and its byte offset.
    private func forEachLine(from start: UInt64, limit: Int, window: Int = 1024 * 1024, _ body: (Data, UInt64) -> Void) {
        var position = start
        var remaining = limit
        var size = window
        while remaining > 0, position < fileSize {
            let data = Self.preadData(fd: fd, offset: position, length: Int(min(UInt64(size), fileSize - position)))
            guard !data.isEmpty else { return }
            let isEOF = position + UInt64(data.count) >= fileSize
            let (lines, offsets, consumed) = Self.completeLines(in: data, isEOF: isEOF, limit: remaining)
            for (line, offset) in zip(lines, offsets) { body(line, position + UInt64(offset)) }
            remaining -= lines.count
            if consumed == 0 {
                // One line longer than the window: read more of it.
                if isEOF || size >= Self.maxLineBytes { return }
                size *= 4
            } else {
                position += UInt64(consumed)
                size = window
            }
        }
    }

    /// Splits off whole lines; the last one counts only at the end of the file. Blank lines are left out, as in the index.
    private static func completeLines(in data: Data, isEOF: Bool, limit: Int) -> (lines: [Data], offsets: [Int], consumed: Int) {
        var lines: [Data] = [], offsets: [Int] = []
        var consumed = 0
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = raw.count
            while consumed < count, lines.count < limit {
                let end: Int
                if let feed = memchr(base + consumed, 0x0A, count - consumed) {
                    end = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(feed))
                } else if isEOF {
                    end = count
                } else {
                    return
                }
                let line = UnsafeBufferPointer(start: base + consumed, count: end - consumed)
                if line.contains(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0D }) {
                    lines.append(Data(line))
                    offsets.append(consumed)
                }
                consumed = min(count, end + 1)
            }
        }
        return (lines, offsets, consumed)
    }

    private func row(from line: Data, displayIndex: Int) -> TableRow {
        if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
            return TableRow(rowIndex: displayIndex, values: columns.map { Self.convertJSONValue(obj[$0.name]) })
        }
        var values = Array(repeating: CellValue.null, count: columns.count)
        if !values.isEmpty { values[0] = .string(String(decoding: line, as: UTF8.self)) }
        return TableRow(rowIndex: displayIndex, values: values)
    }

    /// The rows from one checkpoint to the next, with what identifies each in `matchedRows`.
    private func stretch(from start: UInt64) -> [(id: UInt64, row: TableRow)] {
        if let mem = inMemoryRows {
            return (Int(start)..<min(mem.count, Int(start) + Self.checkpointStride)).map { (UInt64($0), TableRow(rowIndex: $0, values: mem[$0])) }
        }
        var result: [(id: UInt64, row: TableRow)] = []
        forEachLine(from: start, limit: Self.checkpointStride) { line, offset in result.append((offset, row(from: line, displayIndex: 0))) }
        return result
    }

    public func applyQuery(_ query: TableQueryState) async -> Int {
        let search = query.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeFilters = query.activeFilters
        isSortTooLarge = false
        if search.isEmpty && activeFilters.isEmpty && query.sort == nil {
            matchedRows = nil
            return indexedRowCount
        }

        var matched: [UInt64] = []
        var keyed: [(row: UInt64, key: SortKey)] = []
        let sortCol = query.sort?.columnIndex
        let isMatch = { (row: TableRow) -> Bool in
            if !search.isEmpty, !row.values.contains(where: { !$0.isNull && $0.rawStringValue.localizedCaseInsensitiveContains(search) }) { return false }
            return activeFilters.allSatisfy { $0.matches($0.columnIndex < row.values.count ? row.values[$0.columnIndex] : .null) }
        }

        let stretches = inMemoryRows != nil ? stride(from: 0, to: indexedRowCount, by: Self.checkpointStride).map { UInt64($0) } : checkpoints
        for start in stretches {
            if Task.isCancelled { return effectiveTotalRowCount }
            for (id, row) in stretch(from: start) where isMatch(row) {
                if let sortCol {
                    keyed.append((id, SortKey(sortCol < row.values.count ? row.values[sortCol] : .null)))
                } else {
                    matched.append(id)
                }
            }
            if keyed.count > MegaCSVEngine.maxSortedRows {
                isSortTooLarge = true
                matchedRows = nil
                return indexedRowCount
            }
            // Let the table read its rows between stretches of a long search.
            await Task.yield()
        }

        if let sort = query.sort {
            SortKey.sort(&keyed, ascending: sort.ascending)
            matched = keyed.map(\.row)
        }
        guard !Task.isCancelled else { return effectiveTotalRowCount }
        matchedRows = matched
        return matched.count
    }

    public func computeColumnStatistics(columnIndex: Int, maxSampleRows: Int = 50_000) -> ColumnStatistics {
        let colName = columnIndex < columns.count ? columns[columnIndex].name : "Column \(columnIndex + 1)"
        let total = effectiveTotalRowCount
        let count = min(total, maxSampleRows)
        var nonNull = 0, nullCount = 0
        var freq: [String: Int] = [:]
        var minStr: String?, maxStr: String?
        var sum = 0.0, numCount = 0

        for i in 0..<count {
            guard let row = fetchRow(at: i), columnIndex < row.values.count else { continue }
            let cell = row.values[columnIndex]
            if cell.isNull || cell.rawStringValue.isEmpty {
                nullCount += 1
            } else {
                nonNull += 1
                let s = cell.rawStringValue
                freq[s, default: 0] += 1
                if let d = Double(s) { sum += d; numCount += 1 }
                if minStr == nil || s.localizedStandardCompare(minStr!) == .orderedAscending { minStr = s }
                if maxStr == nil || s.localizedStandardCompare(maxStr!) == .orderedDescending { maxStr = s }
            }
        }
        let top = freq.sorted { $0.value > $1.value }.prefix(8).map { ColumnValueFrequency(value: $0.key, count: $0.value) }
        return ColumnStatistics(
            columnName: colName, sampleSize: count, isExact: count == total && isFullyIndexed,
            nonNullCount: nonNull, nullCount: nullCount, distinctCount: freq.count,
            minValue: minStr, maxValue: maxStr, averageNumeric: numCount > 0 ? sum / Double(numCount) : nil,
            topValues: top
        )
    }

    private static func convertJSONValue(_ raw: Any?) -> CellValue {
        guard let raw, !(raw is NSNull) else { return .null }
        if let num = raw as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .boolean(num.boolValue)
            }
            if floor(num.doubleValue) == num.doubleValue && abs(num.doubleValue) < Double(Int64.max) {
                return .integer(num.int64Value)
            }
            return .real(num.doubleValue)
        }
        if let str = raw as? String {
            return .string(str)
        }
        if let data = try? JSONSerialization.data(withJSONObject: raw, options: [.sortedKeys]),
           let json = String(data: data, encoding: .utf8) {
            return .string(json)
        }
        return .string(String(describing: raw))
    }

    private static func preadData(fd: Int32, offset: UInt64, length: Int) -> Data {
        guard length > 0 else { return Data() }
        var data = Data(count: length)
        let bytesRead: Int = data.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return -1 }
            return Darwin.pread(fd, base, length, off_t(offset))
        }
        if bytesRead <= 0 { return Data() }
        if bytesRead < length { data.removeSubrange(bytesRead..<length) }
        return data
    }
}
