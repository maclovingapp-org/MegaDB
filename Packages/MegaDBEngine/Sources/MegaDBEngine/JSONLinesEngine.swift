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
    private var filteredIndices: [Int]?
    private var sortedIndices: [Int]?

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
        let probeLen = Int(min(UInt64(512 * 1024), fileSize))
        let probe = Self.preadData(fd: fd, offset: 0, length: probeLen)
        let lines = probe.split(separator: 0x0A, omittingEmptySubsequences: true)

        var orderedKeys: [String] = []
        var keySet: Set<String> = []
        var sampleMaps: [[String: Any]] = []

        for line in lines.prefix(100) {
            if let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] {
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
        for obj in objects.prefix(500) {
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
        filteredIndices?.count ?? sortedIndices?.count ?? indexedRowCount
    }

    public func fetchRow(at displayIndex: Int) -> TableRow? {
        guard displayIndex >= 0 else { return nil }
        let actualIndex: Int
        if let mapped = filteredIndices ?? sortedIndices {
            guard displayIndex < mapped.count else { return nil }
            actualIndex = mapped[displayIndex]
        } else {
            actualIndex = displayIndex
        }

        if let mem = inMemoryRows {
            guard actualIndex < mem.count else { return nil }
            return TableRow(rowIndex: displayIndex, values: mem[actualIndex])
        }

        return readJSONLRow(at: actualIndex, displayIndex: displayIndex)
    }

    private func readJSONLRow(at rowIndex: Int, displayIndex: Int) -> TableRow? {
        let cpIdx = rowIndex / Self.checkpointStride
        guard cpIdx < checkpoints.count else { return nil }
        let startByte = checkpoints[cpIdx]
        let toSkip = rowIndex - cpIdx * Self.checkpointStride

        let readLen = Int(min(UInt64(max(65536, (toSkip + 4) * 1024)), fileSize - startByte))
        let chunk = Self.preadData(fd: fd, offset: startByte, length: readLen)
        let lines = chunk.split(separator: 0x0A, omittingEmptySubsequences: true)
        guard toSkip < lines.count else { return nil }
        let lineData = Data(lines[toSkip])

        if let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] {
            let values = columns.map { Self.convertJSONValue(obj[$0.name]) }
            return TableRow(rowIndex: displayIndex, values: values)
        } else {
            let text = String(decoding: lineData, as: UTF8.self)
            var values = Array(repeating: CellValue.null, count: columns.count)
            if !values.isEmpty { values[0] = .string(text) }
            return TableRow(rowIndex: displayIndex, values: values)
        }
    }

    public func applyQuery(_ query: TableQueryState) async -> Int {
        let search = query.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeFilters = query.activeFilters
        if search.isEmpty && activeFilters.isEmpty && query.sort == nil {
            filteredIndices = nil
            sortedIndices = nil
            return indexedRowCount
        }

        let limit = min(indexedRowCount, 500_000)
        var matched: [(Int, CellValue?)] = []
        let sortCol = query.sort?.columnIndex

        for idx in 0..<limit {
            if Task.isCancelled { break }
            guard let row = (inMemoryRows != nil ? TableRow(rowIndex: idx, values: inMemoryRows![idx]) : readJSONLRow(at: idx, displayIndex: idx)) else { continue }

            if !search.isEmpty {
                let hit = row.values.contains { !$0.isNull && $0.rawStringValue.localizedCaseInsensitiveContains(search) }
                if !hit { continue }
            }
            if !activeFilters.isEmpty {
                var ok = true
                for f in activeFilters {
                    let c = f.columnIndex < row.values.count ? row.values[f.columnIndex] : .null
                    if !f.matches(c) { ok = false; break }
                }
                if !ok { continue }
            }
            let key = sortCol.flatMap { $0 < row.values.count ? row.values[$0] : .null }
            matched.append((idx, key))
        }

        if let sort = query.sort {
            matched.sort { a, b in
                let cmp = CellValue.compare(a.1 ?? .null, b.1 ?? .null)
                return sort.ascending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
            }
        }
        let ids = matched.map(\.0)
        if !search.isEmpty || !activeFilters.isEmpty {
            filteredIndices = ids
            sortedIndices = nil
        } else {
            filteredIndices = nil
            sortedIndices = ids
        }
        return ids.count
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
