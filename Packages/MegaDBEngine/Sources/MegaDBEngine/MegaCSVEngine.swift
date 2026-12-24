import Darwin
import Foundation

/// High-performance, lock-free-scanning engine for delimited text files (CSV, TSV, PSV) scaling to 50 GB+ and 500M+ rows.
/// Background indexing and streaming search/filter run off-actor on dedicated POSIX `pread` file descriptors so
/// interactive table scrolling (`fetchRows`) NEVER blocks on indexing or filtering.
public actor MegaCSVEngine {
    public static let checkpointStride: Int = 1024
    private static let scanBufferSize: Int = 4 * 1024 * 1024 // 4 MB aligned streaming chunks
    private static let maxRecordBytes: Int = 1 << 30         // a longer record is a quote that never closes
    /// Sorting keeps a key for every row in memory, so there is a limit. Filtering keeps 8 bytes per match and has none.
    static let maxSortedRows: Int = 20_000_000
    private static let initialProbeBytes: Int = 512 * 1024   // 512 KB instant-open probe

    public let url: URL
    public private(set) var fileSize: UInt64
    public private(set) var options: CSVParseOptions
    public private(set) var columns: [ColumnDescriptor] = []

    private var dataStartOffset: UInt64 = 0
    private var bomLength: UInt64 = 0

    /// Sparse checkpoints: `checkpoints[k]` is the exact byte offset of data row `k * checkpointStride`.
    private var checkpoints: [UInt64] = []
    public private(set) var indexedRowCount: Int = 0
    public private(set) var indexedByteOffset: UInt64 = 0
    public private(set) var isFullyIndexed: Bool = false

    /// Persistent read-only POSIX file descriptor for fast random-access `pread`.
    private var fd: Int32 = -1

    /// LRU cache keyed by row-block index (`rowIndex / cacheBlockSize`).
    private static let cacheBlockSize: Int = 128
    private static let maxCachedBlocks: Int = 96
    private var blockCache: [Int: [TableRow]] = [:]
    private var blockLRUOrder: [Int] = []

    /// Sparse in-memory edit overlay (zero file rewrite until Save / Export).
    /// Keyed by the byte offset of the record in the file, never by on-screen position: a search, filter or sort
    /// changes positions, and an edit must stay with its own row.
    private var cellEdits: [UInt64: [Int: CellValue]] = [:]
    private var appendedRows: [[CellValue]] = []

    /// Active filtered / sorted row byte offsets.
    private var filteredRowOffsets: [UInt64]?
    private var sortedRowOffsets: [UInt64]?
    private var generation: Int = 0
    /// The last query asked to sort more than `maxSortedRows` rows, and nothing was sorted.
    public private(set) var isSortTooLarge = false
    private var openedFile: FileIdentity?

    /// Tells whether the file was changed by something else since it was opened.
    private struct FileIdentity: Equatable {
        let inode: UInt64, size: Int64, seconds: Int, nanoseconds: Int
        init(_ st: stat) {
            inode = st.st_ino; size = st.st_size
            seconds = st.st_mtimespec.tv_sec; nanoseconds = st.st_mtimespec.tv_nsec
        }
    }

    public init(url: URL, options: CSVParseOptions? = nil) throws {
        self.url = url
        let descriptor = Darwin.open(url.path, O_RDONLY)
        guard descriptor >= 0 else {
            throw MegaDBError.fileOpenFailed(url, errno)
        }
        var st = stat()
        guard fstat(descriptor, &st) == 0 else {
            let err = errno
            Darwin.close(descriptor)
            throw MegaDBError.fileOpenFailed(url, err)
        }
        self.fd = descriptor
        self.fileSize = UInt64(max(0, st.st_size))
        self.openedFile = FileIdentity(st)

        let sampleLen = Int(min(UInt64(65536), self.fileSize))
        let sampleData = Self.preadData(fd: descriptor, offset: 0, length: sampleLen)

        let initOpts = options ?? CSVAutoDetector.detect(sampleData: sampleData, fileExtension: url.pathExtension)
        self.options = initOpts

        let bootstrap = Self.computeInitialProbe(fd: descriptor, fileSize: self.fileSize, options: initOpts)
        self.bomLength = bootstrap.bomLength
        self.columns = bootstrap.columns
        self.dataStartOffset = bootstrap.dataStartOffset
        self.checkpoints = bootstrap.checkpoints
        self.indexedRowCount = bootstrap.indexedRowCount
        self.indexedByteOffset = bootstrap.indexedByteOffset
        self.isFullyIndexed = bootstrap.isFullyIndexed
    }

    deinit {
        if fd >= 0 {
            Darwin.close(fd)
        }
    }

    // MARK: - Instant Open Bootstrap

    private struct BootstrapState {
        let bomLength: UInt64
        let columns: [ColumnDescriptor]
        let dataStartOffset: UInt64
        let checkpoints: [UInt64]
        let indexedRowCount: Int
        let indexedByteOffset: UInt64
        let isFullyIndexed: Bool
    }

    private func bootstrapInitialProbe() {
        generation &+= 1
        blockCache.removeAll()
        blockLRUOrder.removeAll()
        filteredRowOffsets = nil
        sortedRowOffsets = nil

        let state = Self.computeInitialProbe(fd: fd, fileSize: fileSize, options: options)
        self.bomLength = state.bomLength
        self.columns = state.columns
        self.dataStartOffset = state.dataStartOffset
        self.checkpoints = state.checkpoints
        self.indexedRowCount = state.indexedRowCount
        self.indexedByteOffset = state.indexedByteOffset
        self.isFullyIndexed = state.isFullyIndexed
    }

    private static func computeInitialProbe(fd: Int32, fileSize: UInt64, options: CSVParseOptions) -> BootstrapState {
        let probeLen = Int(min(UInt64(Self.initialProbeBytes), fileSize))
        let probeData = Self.preadData(fd: fd, offset: 0, length: probeLen)
        let bom = UInt64(Self.bomLengthFor(encoding: options.encoding, leadingBytes: probeData))

        guard fileSize > bom else {
            return BootstrapState(
                bomLength: bom, columns: [], dataStartOffset: bom,
                checkpoints: [], indexedRowCount: 0, indexedByteOffset: fileSize, isFullyIndexed: true
            )
        }

        let recordRanges = Self.scanRecordByteRanges(
            in: probeData, baseOffset: 0, startOffset: bom,
            isEOF: UInt64(probeLen) >= fileSize, maxRecords: 200, options: options
        )

        var sampleParsedRows: [[CellValue]] = []
        var headerNames: [String] = []
        let dataStart: UInt64

        if options.hasHeaderRow, let first = recordRanges.first {
            let slice = probeData.subdata(in: Int(first.start)..<Int(first.end))
            headerNames = CSVLineParser.parseLine(slice, delimiter: options.delimiter, quote: options.quote, encoding: options.encoding)
            dataStart = first.nextStart
            for range in recordRanges.dropFirst().prefix(64) {
                let rowSlice = probeData.subdata(in: Int(range.start)..<Int(range.end))
                let fields = CSVLineParser.parseLine(rowSlice, delimiter: options.delimiter, quote: options.quote, encoding: options.encoding)
                sampleParsedRows.append(fields.map { $0.isEmpty ? .null : .string($0) })
            }
        } else {
            dataStart = bom
            for range in recordRanges.prefix(64) {
                let rowSlice = probeData.subdata(in: Int(range.start)..<Int(range.end))
                let fields = CSVLineParser.parseLine(rowSlice, delimiter: options.delimiter, quote: options.quote, encoding: options.encoding)
                sampleParsedRows.append(fields.map { $0.isEmpty ? .null : .string($0) })
            }
            let maxCols = sampleParsedRows.map(\.count).max() ?? 0
            headerNames = (0..<maxCols).map { "Column \($0 + 1)" }
        }

        let colCount = max(headerNames.count, sampleParsedRows.map(\.count).max() ?? 0)
        if headerNames.count < colCount {
            for i in headerNames.count..<colCount { headerNames.append("Column \(i + 1)") }
        }
        let inferredTypes = TypeInference.inferColumnTypes(sampleRows: sampleParsedRows, columnCount: colCount)
        let cols = (0..<colCount).map { idx in
            let rawName = headerNames[idx].trimmingCharacters(in: .whitespacesAndNewlines)
            let name = rawName.isEmpty ? "Column \(idx + 1)" : rawName
            return ColumnDescriptor(index: idx, name: name, declaredType: "", inferredType: idx < inferredTypes.count ? inferredTypes[idx] : .text)
        }

        let dataRecords = options.hasHeaderRow ? Array(recordRanges.dropFirst()) : recordRanges
        if !dataRecords.isEmpty {
            let lastNext = dataRecords.last?.nextStart ?? dataStart
            return BootstrapState(
                bomLength: bom, columns: cols, dataStartOffset: dataStart,
                checkpoints: [dataStart], indexedRowCount: dataRecords.count,
                indexedByteOffset: lastNext, isFullyIndexed: lastNext >= fileSize
            )
        } else {
            return BootstrapState(
                bomLength: bom, columns: cols, dataStartOffset: dataStart,
                checkpoints: [], indexedRowCount: 0, indexedByteOffset: fileSize, isFullyIndexed: true
            )
        }
    }

    public func updateOptions(_ newOptions: CSVParseOptions) {
        self.options = newOptions
        self.cellEdits.removeAll()
        self.appendedRows.removeAll()
        bootstrapInitialProbe()
    }

    private func applyIndexSnapshot(
        checkpoints: [UInt64],
        rowCount: Int,
        byteOffset: UInt64,
        isComplete: Bool,
        expectedGeneration: Int
    ) {
        guard generation == expectedGeneration else { return }
        self.checkpoints = checkpoints
        self.indexedRowCount = rowCount
        self.indexedByteOffset = byteOffset
        if isComplete { self.isFullyIndexed = true }
    }

    // MARK: - Off-Actor Background Sparse Full-File Indexer (Zero UI / Scroll Contention)

    public func buildFullIndex(
        onProgress: @escaping @Sendable (IndexingProgress) -> Void
    ) async {
        if isFullyIndexed {
            onProgress(IndexingProgress(
                indexedBytes: fileSize, totalBytes: fileSize,
                indexedRows: indexedRowCount, isComplete: true, statusMessage: "Indexed"
            ))
            return
        }

        let filePath = self.url.path
        let totalSize = self.fileSize
        let startByte = self.dataStartOffset
        let quoteByte = self.options.quote
        let delimiterByte = self.options.delimiter
        let isUTF16 = (options.encoding == .utf16LittleEndian || options.encoding == .utf16BigEndian)
        let isUTF16LE = (options.encoding == .utf16LittleEndian)
        let gen = self.generation
        let stride = Self.checkpointStride

        // Run the entire multi-GB scan OFF-ACTOR on its own read-only POSIX fd so `fetchRows` is never blocked.
        let scanTask = Task.detached(priority: .utility) { () -> ([UInt64], Int, UInt64, Bool) in
            let scanFD = Darwin.open(filePath, O_RDONLY)
            guard scanFD >= 0 else { return ([], 0, startByte, true) }
            defer { Darwin.close(scanFD) }

            // Hint sequential read-ahead to macOS kernel for maximum NVMe throughput
            _ = Darwin.fcntl(scanFD, F_RDAHEAD, 1)

            var localCheckpoints: [UInt64] = []
            if startByte < totalSize { localCheckpoints.append(startByte) }

            var buffer = [UInt8](repeating: 0, count: Self.scanBufferSize)
            var offset: UInt64 = startByte
            var rowCount = 0
            var quotes = QuoteTracker(delimiter: delimiterByte)
            var lastByte: UInt8 = 0x0A
            var sawBytesInCurrentRow = false
            var lastEmit = CFAbsoluteTimeGetCurrent()
            var cancelled = false

            while offset < totalSize {
                if Task.isCancelled {
                    cancelled = true
                    break
                }

                let toRead = Int(min(UInt64(Self.scanBufferSize), totalSize - offset))
                let bytesRead: Int = buffer.withUnsafeMutableBytes { rawBuf in
                    guard let base = rawBuf.baseAddress else { return -1 }
                    return Darwin.pread(scanFD, base, toRead, off_t(offset))
                }
                if bytesRead <= 0 { break }

                if isUTF16 {
                    var i = 0
                    var lastUnit: UInt16 = UInt16(lastByte)
                    while i + 1 < bytesRead {
                        let lo = buffer[i]
                        let hi = buffer[i + 1]
                        let codeUnit: UInt16 = isUTF16LE
                            ? (UInt16(lo) | (UInt16(hi) << 8))
                            : ((UInt16(lo) << 8) | UInt16(hi))
                        defer { lastUnit = codeUnit }
                        if codeUnit == UInt16(quoteByte) {
                            quotes.quote(at: Int(offset) + i, unit: 2, after: lastUnit)
                            sawBytesInCurrentRow = true
                        } else if codeUnit == 0x000A && !quotes.isOpen {
                            rowCount += 1
                            sawBytesInCurrentRow = false
                            let nextRowOffset = offset + UInt64(i + 2)
                            if nextRowOffset < totalSize && (rowCount % stride == 0) {
                                localCheckpoints.append(nextRowOffset)
                            }
                        } else if codeUnit != 0x000D {
                            sawBytesInCurrentRow = true
                        }
                        i += 2
                    }
                    // Only whether it is a delimiter or line feed matters, and both fit a byte.
                    lastByte = lastUnit < 256 ? UInt8(lastUnit) : 0
                    offset += UInt64(bytesRead - (bytesRead % 2))
                    if bytesRead == 1 { offset += 1 }
                } else {
                    // ARM64 NEON 16-byte SIMD fast path: skips 16 bytes at a time whenever no quote or LF is present.
                    let quoteVec = SIMD16<UInt8>(repeating: quoteByte)
                    let nlVec = SIMD16<UInt8>(repeating: 0x0A)
                    let crVec = SIMD16<UInt8>(repeating: 0x0D)
                    buffer.withUnsafeBufferPointer { ptr in
                        guard let base = ptr.baseAddress else { return }
                        let start = Int(offset)
                        var i = 0
                        while i + 16 <= bytesRead {
                            var chunk = SIMD16<UInt8>()
                            withUnsafeMutableBytes(of: &chunk) { dst in
                                dst.copyMemory(from: UnsafeRawBufferPointer(start: base.advanced(by: i), count: 16))
                            }
                            let hasSpecial = (chunk .== quoteVec) .| (chunk .== nlVec)
                            if !any(hasSpecial) {
                                if !sawBytesInCurrentRow && any(chunk .!= crVec) {
                                    sawBytesInCurrentRow = true
                                }
                                i += 16
                                continue
                            }
                            let laneEnd = i + 16
                            while i < laneEnd {
                                let b = base[i]
                                if b == quoteByte {
                                    quotes.quote(at: start + i, unit: 1, after: UInt16(i > 0 ? base[i - 1] : lastByte))
                                    sawBytesInCurrentRow = true
                                } else if b == 0x0A && !quotes.isOpen {
                                    rowCount += 1
                                    sawBytesInCurrentRow = false
                                    let nextRowOffset = offset + UInt64(i + 1)
                                    if nextRowOffset < totalSize && (rowCount % stride == 0) {
                                        localCheckpoints.append(nextRowOffset)
                                    }
                                } else if b != 0x0D {
                                    sawBytesInCurrentRow = true
                                }
                                i += 1
                            }
                        }
                        while i < bytesRead {
                            let b = base[i]
                            if b == quoteByte {
                                quotes.quote(at: start + i, unit: 1, after: UInt16(i > 0 ? base[i - 1] : lastByte))
                                sawBytesInCurrentRow = true
                            } else if b == 0x0A && !quotes.isOpen {
                                rowCount += 1
                                sawBytesInCurrentRow = false
                                let nextRowOffset = offset + UInt64(i + 1)
                                if nextRowOffset < totalSize && (rowCount % stride == 0) {
                                    localCheckpoints.append(nextRowOffset)
                                }
                            } else if b != 0x0D {
                                sawBytesInCurrentRow = true
                            }
                            i += 1
                        }
                        lastByte = base[bytesRead - 1]
                    }
                    offset += UInt64(bytesRead)
                }

                let now = CFAbsoluteTimeGetCurrent()
                if now - lastEmit >= 0.25 {
                    lastEmit = now
                    let snapCP = localCheckpoints
                    let snapRows = rowCount
                    let snapOff = offset
                    await self.applyIndexSnapshot(
                        checkpoints: snapCP, rowCount: snapRows,
                        byteOffset: snapOff, isComplete: false, expectedGeneration: gen
                    )
                    onProgress(IndexingProgress(
                        indexedBytes: snapOff, totalBytes: totalSize,
                        indexedRows: snapRows, isComplete: false,
                        wasCancelled: false, statusMessage: "Indexing rows…"
                    ))
                }
            }

            if !cancelled && sawBytesInCurrentRow {
                rowCount += 1
            }
            return (localCheckpoints, rowCount, offset, cancelled)
        }

        let (finalCP, finalRows, finalOffset, cancelled) = await withTaskCancellationHandler {
            await scanTask.value
        } onCancel: {
            scanTask.cancel()
        }

        applyIndexSnapshot(
            checkpoints: finalCP, rowCount: finalRows,
            byteOffset: finalOffset, isComplete: !cancelled, expectedGeneration: gen
        )

        onProgress(IndexingProgress(
            indexedBytes: finalOffset, totalBytes: totalSize,
            indexedRows: finalRows, isComplete: !cancelled,
            wasCancelled: cancelled, statusMessage: cancelled ? "Indexing paused" : "Indexed"
        ))
    }

    // MARK: - Random Access Row Fetching

    public var effectiveTotalRowCount: Int {
        if let filtered = filteredRowOffsets { return filtered.count }
        if let sorted = sortedRowOffsets { return sorted.count }
        return max(0, indexedRowCount + appendedRows.count)
    }

    public var hasUnsavedEdits: Bool {
        !cellEdits.isEmpty || !appendedRows.isEmpty
    }

    public var pendingEditCount: Int {
        cellEdits.values.reduce(0) { $0 + $1.count } + appendedRows.count
    }

    public func fetchRow(at displayRowIndex: Int) -> TableRow? {
        guard displayRowIndex >= 0 else { return nil }

        if let offsets = filteredRowOffsets ?? sortedRowOffsets {
            guard displayRowIndex < offsets.count else { return nil }
            return readSingleRow(atByteOffset: offsets[displayRowIndex], displayRowIndex: displayRowIndex)
                .map(applyingEdits)
        }

        let baseRowCount = indexedRowCount
        if displayRowIndex >= baseRowCount {
            let appendIdx = displayRowIndex - baseRowCount
            guard appendIdx < appendedRows.count else { return nil }
            return TableRow(rowIndex: displayRowIndex, recordID: "new:\(appendIdx)", values: appendedRows[appendIdx])
        }

        let blockIndex = displayRowIndex / Self.cacheBlockSize
        let offsetInBlock = displayRowIndex % Self.cacheBlockSize
        let block = loadBlock(blockIndex: blockIndex)
        guard offsetInBlock < block.count else { return nil }
        return applyingEdits(to: block[offsetInBlock])
    }

    /// Record IDs name the record's byte offset and the file generation it was read from, so an ID left over from
    /// before a save or a delimiter change can't point an edit at the wrong row.
    private func makeRecordID(offset: UInt64) -> String { "\(offset)@\(generation)" }

    private func recordOffset(from recordID: String?) -> UInt64? {
        guard let parts = recordID?.split(separator: "@"), parts.count == 2, Int(parts[1]) == generation else { return nil }
        return UInt64(parts[0])
    }

    private func applyingEdits(to row: TableRow) -> TableRow {
        guard !cellEdits.isEmpty, let offset = recordOffset(from: row.recordID), let edits = cellEdits[offset] else { return row }
        var values = row.values
        for (column, value) in edits where column < values.count { values[column] = value }
        return TableRow(rowIndex: row.rowIndex, recordID: row.recordID, values: values)
    }

    public func fetchRows(in range: Range<Int>) -> [TableRow] {
        guard !range.isEmpty else { return [] }
        var result: [TableRow] = []
        result.reserveCapacity(range.count)
        var range = range
        // Exports and statistics read long runs: go through the file once instead of block by block.
        if filteredRowOffsets == nil, sortedRowOffsets == nil, range.count > 2 * Self.cacheBlockSize {
            var row = max(0, range.lowerBound)
            let end = min(range.upperBound, indexedRowCount)
            while row < end, row / Self.checkpointStride < checkpoints.count {
                let checkpoint = row / Self.checkpointStride
                let take = min(end, (checkpoint + 1) * Self.checkpointStride) - row
                result += readConsecutiveRows(
                    startingAt: checkpoints[checkpoint], skipCount: row - checkpoint * Self.checkpointStride,
                    takeCount: take, firstDisplayRowIndex: row
                ).map(applyingEdits)
                row += take
            }
            guard row < range.upperBound else { return result }
            range = row..<range.upperBound
        }
        for idx in range {
            if let row = fetchRow(at: idx) {
                result.append(row)
            }
        }
        return result
    }

    private func loadBlock(blockIndex: Int) -> [TableRow] {
        let blockStartRow = blockIndex * Self.cacheBlockSize
        let blockEndRow = min(indexedRowCount, blockStartRow + Self.cacheBlockSize)
        guard blockStartRow < blockEndRow else { return [] }

        // A block read while the file was still being indexed may be short.
        if let cached = blockCache[blockIndex], cached.count >= blockEndRow - blockStartRow {
            return cached
        }

        let cpIndex = blockStartRow / Self.checkpointStride
        guard cpIndex < checkpoints.count else { return [] }

        let cpOffset = checkpoints[cpIndex]
        let rowsToSkip = blockStartRow - (cpIndex * Self.checkpointStride)

        let parsed = readConsecutiveRows(
            startingAt: cpOffset,
            skipCount: rowsToSkip,
            takeCount: blockEndRow - blockStartRow,
            firstDisplayRowIndex: blockStartRow
        )

        if blockCache.updateValue(parsed, forKey: blockIndex) == nil { blockLRUOrder.append(blockIndex) }
        if blockLRUOrder.count > Self.maxCachedBlocks {
            let evicted = blockLRUOrder.removeFirst()
            blockCache.removeValue(forKey: evicted)
        }
        return parsed
    }

    private func readSingleRow(atByteOffset byteOffset: UInt64, displayRowIndex: Int) -> TableRow? {
        readConsecutiveRows(startingAt: byteOffset, skipCount: 0, takeCount: 1, firstDisplayRowIndex: displayRowIndex).first
    }

    private func readConsecutiveRows(
        startingAt startByte: UInt64,
        skipCount: Int,
        takeCount: Int,
        firstDisplayRowIndex: Int
    ) -> [TableRow] {
        guard takeCount > 0 else { return [] }
        let colCount = columns.count
        var rows: [TableRow] = []
        rows.reserveCapacity(takeCount)
        var position = startByte
        var toSkip = skipCount
        let firstWindow = min(max(65536, (skipCount + takeCount) * 512), 32 * 1024 * 1024)
        var windowSize = firstWindow

        while rows.count < takeCount, position < fileSize {
            let readLen = Int(min(UInt64(windowSize), fileSize - position))
            let data = Self.preadData(fd: fd, offset: position, length: readLen)
            guard !data.isEmpty else { break }
            let isEOF = position + UInt64(data.count) >= fileSize
            let ranges = Self.scanRecordByteRanges(
                in: data, baseOffset: position, startOffset: position,
                isEOF: isEOF, maxRecords: toSkip + takeCount - rows.count, options: options
            )
            guard let last = ranges.last else {
                // One record longer than the window: read more of it.
                if isEOF || windowSize >= Self.maxRecordBytes { break }
                windowSize *= 4
                continue
            }
            for rec in ranges.dropFirst(toSkip) {
                let slice = data.subdata(in: Int(rec.start - position)..<Int(rec.end - position))
                let rawFields = CSVLineParser.parseLine(
                    slice, delimiter: options.delimiter, quote: options.quote, encoding: options.encoding
                )
                var values: [CellValue] = []
                values.reserveCapacity(colCount)
                for c in 0..<colCount {
                    if c < rawFields.count, !rawFields[c].isEmpty {
                        values.append(.string(rawFields[c]))
                    } else {
                        values.append(.null)
                    }
                }
                rows.append(TableRow(rowIndex: firstDisplayRowIndex + rows.count, recordID: makeRecordID(offset: rec.start), values: values))
            }
            toSkip = max(0, toSkip - ranges.count)
            position = last.nextStart
            windowSize = firstWindow
        }
        return rows
    }

    // MARK: - Off-Actor Streaming Search, Filter & Sort

    public func applyQuery(
        _ query: TableQueryState,
        onProgress: (@Sendable (IndexingProgress) -> Void)? = nil
    ) async -> Int {
        let trimmedSearch = query.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeFilters = query.activeFilters

        if trimmedSearch.isEmpty && activeFilters.isEmpty && query.sort == nil {
            filteredRowOffsets = nil
            sortedRowOffsets = nil
            return effectiveTotalRowCount
        }

        let needFilter = !trimmedSearch.isEmpty || !activeFilters.isEmpty
        let filePath = self.url.path
        let totalSize = self.fileSize
        let startByte = self.dataStartOffset
        let opts = self.options
        let sortSpec = query.sort
        let gen = self.generation

        isSortTooLarge = false
        let queryTask = Task.detached(priority: .userInitiated) { () -> [UInt64]? in
            let qfd = Darwin.open(filePath, O_RDONLY)
            guard qfd >= 0 else { return [] }
            defer { Darwin.close(qfd) }
            _ = Darwin.fcntl(qfd, F_RDAHEAD, 1)

            var matched: [UInt64] = []
            var keyed: [(row: UInt64, key: SortKey)] = []
            let sortCol = sortSpec?.columnIndex
            var cursor: UInt64 = startByte
            let normalChunk = 2 * 1024 * 1024
            var chunkSize = normalChunk
            var lastEmit = CFAbsoluteTimeGetCurrent()
            let lowerSearchUTF8 = Array(trimmedSearch.lowercased().utf8)

            while cursor < totalSize {
                if Task.isCancelled { break }
                let readLen = Int(min(UInt64(chunkSize), totalSize - cursor))
                let chunk = Self.preadData(fd: qfd, offset: cursor, length: readLen)
                let isEOF = (cursor + UInt64(readLen)) >= totalSize
                let ranges = Self.scanRecordByteRanges(
                    in: chunk, baseOffset: cursor, startOffset: cursor,
                    isEOF: isEOF, maxRecords: Int.max, options: opts
                )

                if ranges.isEmpty {
                    // One record longer than the chunk: read more of it.
                    if isEOF || chunk.isEmpty || chunkSize >= Self.maxRecordBytes { break }
                    chunkSize *= 4
                    continue
                }
                chunkSize = normalChunk

                for (idx, rec) in ranges.enumerated() {
                    if idx & 0xFF == 0 && Task.isCancelled { break }
                    let localStart = Int(rec.start - cursor)
                    let localEnd = Int(rec.end - cursor)
                    guard localStart >= 0, localEnd <= chunk.count else { continue }
                    let slice = chunk.subdata(in: localStart..<localEnd)

                    // Fast ASCII/UTF-8 byte pre-filter before allocating field Strings
                    if !lowerSearchUTF8.isEmpty && opts.encoding == .utf8 {
                        if !Self.containsCaseInsensitiveASCIIOrUTF8(slice: slice, needleLowerUTF8: lowerSearchUTF8, originalNeedle: trimmedSearch) {
                            continue
                        }
                    }

                    let fields = CSVLineParser.parseLine(slice, delimiter: opts.delimiter, quote: opts.quote, encoding: opts.encoding)
                    let cells = fields.map { $0.isEmpty ? CellValue.null : CellValue.string($0) }

                    if !trimmedSearch.isEmpty {
                        let anyMatch = cells.contains { !$0.isNull && $0.rawStringValue.localizedCaseInsensitiveContains(trimmedSearch) }
                        if !anyMatch { continue }
                    }

                    if !activeFilters.isEmpty {
                        var passesAll = true
                        for cond in activeFilters {
                            let cell = cond.columnIndex < cells.count ? cells[cond.columnIndex] : .null
                            if !cond.matches(cell) { passesAll = false; break }
                        }
                        if !passesAll { continue }
                    }

                    if let sortCol {
                        keyed.append((rec.start, SortKey(sortCol < cells.count ? cells[sortCol] : .null)))
                    } else {
                        matched.append(rec.start)
                    }
                }

                if keyed.count > Self.maxSortedRows { return nil }
                if Task.isCancelled { break }
                cursor = ranges.last?.nextStart ?? (cursor + UInt64(readLen))

                let now = CFAbsoluteTimeGetCurrent()
                if let onProgress, now - lastEmit >= 0.18 {
                    lastEmit = now
                    onProgress(IndexingProgress(
                        indexedBytes: cursor, totalBytes: totalSize,
                        indexedRows: matched.count + keyed.count, isComplete: false,
                        statusMessage: needFilter ? "Filtering (\((matched.count + keyed.count).formatted()) matches)…" : "Sorting…"
                    ))
                }
            }

            if !Task.isCancelled, let sortSpec {
                SortKey.sort(&keyed, ascending: sortSpec.ascending)
                return keyed.map(\.row)
            }
            return matched
        }

        let found = await withTaskCancellationHandler {
            await queryTask.value
        } onCancel: {
            queryTask.cancel()
        }

        // Offsets found in a file that has since been saved or re-read don't apply any more.
        if Task.isCancelled || gen != generation {
            return effectiveTotalRowCount
        }

        guard let offsets = found else {
            isSortTooLarge = true
            filteredRowOffsets = nil
            sortedRowOffsets = nil
            return effectiveTotalRowCount
        }

        if needFilter {
            filteredRowOffsets = offsets
            sortedRowOffsets = nil
        } else {
            filteredRowOffsets = nil
            sortedRowOffsets = offsets
        }

        onProgress?(IndexingProgress(
            indexedBytes: totalSize, totalBytes: totalSize,
            indexedRows: offsets.count, isComplete: true, statusMessage: "Ready"
        ))
        return offsets.count
    }

    private static func containsCaseInsensitiveASCIIOrUTF8(slice: Data, needleLowerUTF8: [UInt8], originalNeedle: String) -> Bool {
        // Fast pure-ASCII byte scan when needle is ASCII (avoids allocating Swift String for 99% of non-matching rows)
        if needleLowerUTF8.allSatisfy({ $0 < 128 }) {
            let nLen = needleLowerUTF8.count
            guard slice.count >= nLen else { return false }
            let first = needleLowerUTF8[0]
            return slice.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
                let limit = slice.count - nLen
                for i in 0...limit {
                    var b = base[i]
                    if b >= 65 && b <= 90 { b += 32 }
                    if b == first {
                        var ok = true
                        for j in 1..<nLen {
                            var c = base[i + j]
                            if c >= 65 && c <= 90 { c += 32 }
                            if c != needleLowerUTF8[j] { ok = false; break }
                        }
                        if ok { return true }
                    }
                }
                return false
            }
        }
        return String(decoding: slice, as: UTF8.self).localizedCaseInsensitiveContains(originalNeedle)
    }

    // MARK: - Inline Editing & Atomic Streaming Save

    /// Edits the row shown at `rowIndex` in the current view.
    public func setCellValue(_ value: CellValue, rowIndex: Int, columnIndex: Int) throws {
        try setCellValue(value, recordID: fetchRow(at: rowIndex)?.recordID, columnIndex: columnIndex)
    }

    public func setCellValue(_ value: CellValue, recordID: String?, columnIndex: Int) throws {
        guard columnIndex >= 0, columnIndex < columns.count else { throw MegaDBError.editFailed("That column no longer exists.") }
        if let recordID, recordID.hasPrefix("new:"), let index = Int(recordID.dropFirst(4)), appendedRows.indices.contains(index) {
            appendedRows[index][columnIndex] = value
            return
        }
        guard let offset = recordOffset(from: recordID) else {
            throw MegaDBError.editFailed("The table was reloaded. Select the cell and try again.")
        }
        cellEdits[offset, default: [:]][columnIndex] = value
    }

    public func appendEmptyRow() -> Int {
        let newRow = Array(repeating: CellValue.null, count: columns.count)
        appendedRows.append(newRow)
        return indexedRowCount + appendedRows.count - 1
    }

    public func revertEdits() {
        cellEdits.removeAll()
        appendedRows.removeAll()
    }

    /// Copies the original file byte for byte and rewrites only the edited records, so the result never depends on
    /// the current search, filter, sort or on how much of the file has been indexed. The original is replaced only
    /// after the whole new file is on disk.
    public func saveEdits(to destinationURL: URL? = nil) throws {
        let targetURL = destinationURL ?? self.url
        let isInPlace = targetURL.standardizedFileURL == self.url.standardizedFileURL
        try checkFileUnchanged(inPlace: isInPlace)

        // The system's replacement folder: a sandboxed app may not create files next to the target.
        let tempDirectory = try FileManager.default.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: targetURL, create: true
        )
        defer { try? FileManager.default.removeItem(at: tempDirectory) }
        let tempURL = tempDirectory.appendingPathComponent(targetURL.lastPathComponent)
        try Data().write(to: tempURL)
        let outHandle = try FileHandle(forWritingTo: tempURL)
        defer { try? outHandle.close() }

        var cursor: UInt64 = 0
        for (offset, edits) in cellEdits.sorted(by: { $0.key < $1.key }) {
            let (raw, record) = try readRecord(at: offset)
            guard offset >= cursor else { throw MegaDBError.editFailed("Two edited rows overlap. Nothing was saved.") }
            try copyBytes(from: cursor, to: offset, into: outHandle)
            let content = raw.prefix(Int(record.end - record.start))
            guard String(data: content, encoding: options.encoding.stringEncoding) != nil else {
                throw MegaDBError.editFailed("An edited row can't be read as \(options.encoding.rawValue). Choose the right encoding and try again. Nothing was saved.")
            }
            var fields = CSVLineParser.parseLine(
                Data(content), delimiter: options.delimiter, quote: options.quote, encoding: options.encoding
            )
            for (column, value) in edits {
                while fields.count <= column { fields.append("") }
                fields[column] = value.rawStringValue
            }
            try outHandle.write(contentsOf: encodeRecord(fields))
            try outHandle.write(contentsOf: Data(raw.dropFirst(content.count)))
            cursor = record.nextStart
        }
        try copyBytes(from: cursor, to: fileSize, into: outHandle)

        if !appendedRows.isEmpty {
            let terminator = try lineTerminator()
            if fileSize > bomLength, try !endsWithLineFeed() { try outHandle.write(contentsOf: terminator) }
            for extra in appendedRows {
                try outHandle.write(contentsOf: encodeRecord(extra.map(\.rawStringValue)))
                try outHandle.write(contentsOf: terminator)
            }
        }

        try outHandle.synchronize()
        try outHandle.close()
        try checkFileUnchanged(inPlace: isInPlace)

        if FileManager.default.fileExists(atPath: targetURL.path) {
            _ = try FileManager.default.replaceItemAt(targetURL, withItemAt: tempURL)
        } else {
            try FileManager.default.moveItem(at: tempURL, to: targetURL)
        }

        if isInPlace {
            // The new file is in place, so these edits are saved whatever happens next.
            cellEdits.removeAll()
            appendedRows.removeAll()
            let newFD = Darwin.open(targetURL.path, O_RDONLY)
            guard newFD >= 0 else { throw MegaDBError.fileOpenFailed(targetURL, errno) }
            var st = stat()
            fstat(newFD, &st)
            if fd >= 0 { Darwin.close(fd) }
            fd = newFD
            fileSize = UInt64(max(0, st.st_size))
            openedFile = FileIdentity(st)
            bootstrapInitialProbe()
        }
    }

    private func checkFileUnchanged(inPlace: Bool) throws {
        var open = stat(), onDisk = stat()
        let contentChanged = fstat(fd, &open) != 0 || FileIdentity(open) != openedFile
        // A file another app replaced is still readable through our descriptor, so Save As keeps working.
        let replaced = inPlace && (stat(url.path, &onDisk) != 0 || FileIdentity(onDisk) != openedFile)
        if contentChanged || replaced {
            throw MegaDBError.editFailed("“\(url.lastPathComponent)” was changed or moved by another app since you opened it. Nothing was saved.")
        }
    }

    /// The raw bytes of one record, line ending included.
    private func readRecord(at offset: UInt64) throws -> (Data, ByteRecordRange) {
        var window: UInt64 = 65536
        while offset < fileSize {
            let length = min(window, fileSize - offset)
            let data = Self.preadData(fd: fd, offset: offset, length: Int(length))
            guard data.count == Int(length) else { break }
            let isEOF = offset + length >= fileSize
            if let record = Self.scanRecordByteRanges(
                in: data, baseOffset: offset, startOffset: offset, isEOF: isEOF, maxRecords: 1, options: options
            ).first {
                return (data.prefix(Int(record.nextStart - offset)), record)
            }
            if isEOF || window >= 1 << 30 { break }
            window *= 4
        }
        throw MegaDBError.editFailed("An edited row could not be read from the file. Nothing was saved.")
    }

    private func copyBytes(from start: UInt64, to end: UInt64, into handle: FileHandle) throws {
        var offset = start
        while offset < end {
            let length = Int(min(UInt64(Self.scanBufferSize), end - offset))
            try autoreleasepool {
                let data = Self.preadData(fd: fd, offset: offset, length: length)
                guard !data.isEmpty else { throw MegaDBError.editFailed("The original file could not be read to its end. Nothing was saved.") }
                try handle.write(contentsOf: data)
                offset += UInt64(data.count)
            }
        }
    }

    private func encodeText(_ text: String) throws -> Data {
        guard let data = text.data(using: options.encoding.stringEncoding) else {
            throw MegaDBError.editFailed("An edit has characters that \(options.encoding.rawValue) can't store. Nothing was saved.")
        }
        return data
    }

    private func encodeRecord(_ fields: [String]) throws -> Data {
        let delimiter = String(UnicodeScalar(options.delimiter))
        let quote = String(UnicodeScalar(options.quote))
        let line = fields.map { field -> String in
            // Scalars, because Swift sees CR LF as one character that contains neither "\r" nor "\n".
            let needsQuotes = field.unicodeScalars.contains {
                $0 == "\n" || $0 == "\r" || $0 == UnicodeScalar(options.delimiter) || $0 == UnicodeScalar(options.quote)
            }
            return needsQuotes ? quote + field.replacingOccurrences(of: quote, with: quote + quote) + quote : field
        }.joined(separator: delimiter)
        return try encodeText(line)
    }

    /// The line ending the file already uses, taken from its first record.
    private func lineTerminator() throws -> Data {
        if fileSize > bomLength, let (raw, record) = try? readRecord(at: bomLength) {
            let ending = Data(raw.dropFirst(Int(record.end - record.start)))
            if !ending.isEmpty { return ending }
        }
        return try encodeText("\n")
    }

    private func endsWithLineFeed() throws -> Bool {
        let feed = try encodeText("\n")
        guard fileSize >= UInt64(feed.count) else { return false }
        return Self.preadData(fd: fd, offset: fileSize - UInt64(feed.count), length: feed.count) == feed
    }

    // MARK: - Column Statistics

    public func computeColumnStatistics(columnIndex: Int, maxSampleRows: Int = 50_000) -> ColumnStatistics {
        let colName = columnIndex < columns.count ? columns[columnIndex].name : "Column \(columnIndex + 1)"
        let total = effectiveTotalRowCount
        let countToScan = min(total, maxSampleRows)
        var nonNull = 0, nullCount = 0
        var freq: [String: Int] = [:]
        var minStr: String?, maxStr: String?
        var numericSum = 0.0, numericCount = 0

        for start in stride(from: 0, to: countToScan, by: Self.checkpointStride) {
          if Task.isCancelled { break }
          for row in fetchRows(in: start..<min(countToScan, start + Self.checkpointStride)) where columnIndex < row.values.count {
            let cell = row.values[columnIndex]
            if cell.isNull || cell.rawStringValue.isEmpty {
                nullCount += 1
            } else {
                nonNull += 1
                let s = cell.rawStringValue
                if freq.count < 50_000 || freq[s] != nil { freq[s, default: 0] += 1 }
                if let num = Double(s) { numericSum += num; numericCount += 1 }
                if minStr == nil || s.localizedStandardCompare(minStr!) == .orderedAscending { minStr = s }
                if maxStr == nil || s.localizedStandardCompare(maxStr!) == .orderedDescending { maxStr = s }
            }
          }
        }

        let topValues = freq.sorted { $0.value > $1.value }.prefix(8)
            .map { ColumnValueFrequency(value: $0.key, count: $0.value) }

        return ColumnStatistics(
            columnName: colName, sampleSize: countToScan, isExact: countToScan == total && isFullyIndexed,
            nonNullCount: nonNull, nullCount: nullCount, distinctCount: freq.count,
            minValue: minStr, maxValue: maxStr,
            averageNumeric: numericCount > 0 ? (numericSum / Double(numericCount)) : nil,
            topValues: topValues
        )
    }

    // MARK: - Low-Level Record Scanner & `pread`

    /// Decides what a quote character means. One at the start of a field opens it; inside, a quote closes it unless
    /// another follows at once. Any other quote (5" pipe) is only a character, as `CSVLineParser` reads it.
    private struct QuoteTracker {
        private(set) var isOpen = false
        private let delimiter: UInt16
        private var closedAt = Int.min / 2

        init(delimiter: UInt8) { self.delimiter = UInt16(delimiter) }

        @inline(__always)
        mutating func quote(at position: Int, unit: Int, after previous: UInt16) {
            if isOpen {
                isOpen = false
                closedAt = position
            } else if closedAt + unit == position || previous == delimiter || previous == 0x0A {
                isOpen = true
            }
        }
    }

    private struct ByteRecordRange {
        let start: UInt64
        let end: UInt64
        let nextStart: UInt64
    }

    private static func scanRecordByteRanges(
        in data: Data,
        baseOffset: UInt64,
        startOffset: UInt64,
        isEOF: Bool,
        maxRecords: Int,
        options: CSVParseOptions
    ) -> [ByteRecordRange] {
        guard startOffset >= baseOffset else { return [] }
        let startIdx = Int(startOffset - baseOffset)
        guard startIdx < data.count else { return [] }

        let quoteByte = options.quote
        let isUTF16 = (options.encoding == .utf16LittleEndian || options.encoding == .utf16BigEndian)
        let isUTF16LE = (options.encoding == .utf16LittleEndian)

        var ranges: [ByteRecordRange] = []
        var recStart = startIdx
        var quotes = QuoteTracker(delimiter: options.delimiter)

        data.withUnsafeBytes { raw in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = data.count

            if isUTF16 {
                var i = startIdx
                var lastUnit: UInt16 = 0x0A
                while i + 1 < count && ranges.count < maxRecords {
                    let codeUnit: UInt16 = isUTF16LE
                        ? (UInt16(bytes[i]) | (UInt16(bytes[i + 1]) << 8))
                        : ((UInt16(bytes[i]) << 8) | UInt16(bytes[i + 1]))
                    defer { lastUnit = codeUnit }
                    if codeUnit == UInt16(quoteByte) {
                        quotes.quote(at: i, unit: 2, after: lastUnit)
                    } else if codeUnit == 0x000A && !quotes.isOpen {
                        var recEnd = i
                        if recEnd >= recStart + 2 {
                            let prevUnit: UInt16 = isUTF16LE
                                ? (UInt16(bytes[recEnd - 2]) | (UInt16(bytes[recEnd - 1]) << 8))
                                : ((UInt16(bytes[recEnd - 2]) << 8) | UInt16(bytes[recEnd - 1]))
                            if prevUnit == 0x000D { recEnd -= 2 }
                        }
                        ranges.append(ByteRecordRange(
                            start: baseOffset + UInt64(recStart),
                            end: baseOffset + UInt64(recEnd),
                            nextStart: baseOffset + UInt64(i + 2)
                        ))
                        recStart = i + 2
                    }
                    i += 2
                }
                if isEOF && recStart < count && ranges.count < maxRecords {
                    ranges.append(ByteRecordRange(
                        start: baseOffset + UInt64(recStart),
                        end: baseOffset + UInt64(count),
                        nextStart: baseOffset + UInt64(count)
                    ))
                }
            } else {
                var i = startIdx
                while i < count && ranges.count < maxRecords {
                    let b = bytes[i]
                    if b == quoteByte {
                        quotes.quote(at: i, unit: 1, after: i > startIdx ? UInt16(bytes[i - 1]) : 0x0A)
                    } else if b == 0x0A && !quotes.isOpen {
                        var recEnd = i
                        if recEnd > recStart && bytes[recEnd - 1] == 0x0D { recEnd -= 1 }
                        ranges.append(ByteRecordRange(
                            start: baseOffset + UInt64(recStart),
                            end: baseOffset + UInt64(recEnd),
                            nextStart: baseOffset + UInt64(i + 1)
                        ))
                        recStart = i + 1
                    }
                    i += 1
                }
                if isEOF && recStart < count && ranges.count < maxRecords {
                    var recEnd = count
                    if recEnd > recStart && bytes[recEnd - 1] == 0x0D { recEnd -= 1 }
                    if recEnd > recStart {
                        ranges.append(ByteRecordRange(
                            start: baseOffset + UInt64(recStart),
                            end: baseOffset + UInt64(recEnd),
                            nextStart: baseOffset + UInt64(count)
                        ))
                    }
                }
            }
        }
        return ranges
    }

    private static func bomLengthFor(encoding: TextEncodingOption, leadingBytes: Data) -> Int {
        let b = Array(leadingBytes.prefix(3))
        if encoding == .utf8 && b.count >= 3 && b[0] == 0xEF && b[1] == 0xBB && b[2] == 0xBF { return 3 }
        if encoding == .utf16LittleEndian && b.count >= 2 && b[0] == 0xFF && b[1] == 0xFE { return 2 }
        if encoding == .utf16BigEndian && b.count >= 2 && b[0] == 0xFE && b[1] == 0xFF { return 2 }
        return 0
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
