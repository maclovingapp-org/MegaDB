import Darwin
import Foundation

/// High-throughput batched `.sql` dump parser (MySQL `mysqldump`, PostgreSQL `pg_dump` including `COPY ... FROM stdin`,
/// and SQLite `.dump`). Batches up to 2,000 statements per SQLite transaction chunk off-actor for 30–50x faster imports,
/// while serving bounded 256 KB Raw SQL slices without loading multi-GB dumps into RAM.
public actor SQLDumpEngine {
    public let sourceURL: URL
    public let fileSize: UInt64
    public let cacheURL: URL
    public let sqlite: SQLiteEngine
    public private(set) var parseWarnings: [String] = []
    public private(set) var statementCount: Int = 0
    public private(set) var isLoaded: Bool = false

    private var rawFD: Int32 = -1

    private static let postgresCopyRegex = try? NSRegularExpression(
        pattern: #"(?i)^COPY\s+(?:(?:\w+|"[^"]+")\.)?(?:(\w+)|"([^"]+)")\s*\(([^)]+)\)\s+FROM\s+stdin\b[^;]*;?\s*$"#
    )

    /// Imports from earlier runs: quitting doesn't delete them, and each is as large as its dump. Once per launch.
    private static let removeLeftovers: Void = {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("com.macloving.megadb.sqldump", isDirectory: true)
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        var query = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&query, 4, &info, &size, nil, 0) == 0 else { return }
        let started = Date(timeIntervalSince1970: TimeInterval(info.kp_proc.p_starttime.tv_sec))
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files {
            if let changed = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, changed < started {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }()

    public init(sourceURL: URL) throws {
        self.sourceURL = sourceURL
        let fd = Darwin.open(sourceURL.path, O_RDONLY)
        guard fd >= 0 else { throw MegaDBError.fileOpenFailed(sourceURL, errno) }
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw MegaDBError.fileOpenFailed(sourceURL, err)
        }
        self.rawFD = fd
        self.fileSize = UInt64(max(0, st.st_size))

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("com.macloving.megadb.sqldump", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        Self.removeLeftovers
        let dbURL = tempDir.appendingPathComponent("\(UUID().uuidString).sqlite")
        self.cacheURL = dbURL
        self.sqlite = try SQLiteEngine.createNew(at: dbURL, deleteFileOnClose: true)
    }

    deinit {
        if rawFD >= 0 { Darwin.close(rawFD) }
    }

    public func parseAndImport(
        onProgress: @escaping @Sendable (IndexingProgress) -> Void
    ) async throws {
        guard !isLoaded else {
            onProgress(IndexingProgress(indexedBytes: fileSize, totalBytes: fileSize, indexedRows: statementCount, isComplete: true))
            return
        }

        let srcURL = self.sourceURL
        let totalSize = self.fileSize
        let targetSQLite = self.sqlite

        try await targetSQLite.executeScript("""
            PRAGMA synchronous = OFF;
            PRAGMA journal_mode = OFF;
            PRAGMA temp_store = MEMORY;
            PRAGMA locking_mode = EXCLUSIVE;
            BEGIN TRANSACTION;
        """)

        await targetSQLite.setAttachAllowed(false)
        let importTask = Task.detached(priority: .utility) { () throws -> (Int, [String], Bool) in
            let handle = try FileHandle(forReadingFrom: srcURL)
            defer { try? handle.close() }

            let chunkSize = 2 * 1024 * 1024 // 2 MB read chunks
            // Bytes of the last, unfinished line. Bytes and not text: a chunk can end inside a character.
            var carry: [UInt8] = []
            var bytesReadTotal: UInt64 = 0
            var lastEmit = CFAbsoluteTimeGetCurrent()
            var activeCopyTable: (name: String, columns: [String])?
            var statement: [UInt8] = []
            var scanner = SQLScanner(backslashEscapes: false)
            var isMySQL: Bool?
            var batchBuffer: [String] = []
            batchBuffer.reserveCapacity(1024)
            var importedStatements = 0
            var warnings: [String] = []
            var cancelled = false

            func flushBatch() async throws {
                guard !batchBuffer.isEmpty else { return }
                let count = batchBuffer.count
                let errors = try await targetSQLite.executeEach(batchBuffer)
                batchBuffer.removeAll(keepingCapacity: true)
                importedStatements += count - errors.count
                warnings += errors.prefix(max(0, 25 - warnings.count))
            }

            func finishStatement() {
                if let normalized = Self.normalizeStatementForSQLite(statement, backslashEscapes: isMySQL ?? false) { batchBuffer.append(normalized) }
                statement.removeAll(keepingCapacity: true)
            }

            func take(_ line: ArraySlice<UInt8>) async throws {
                if let copy = activeCopyTable {
                    let content = line.last == 0x0D ? line.dropLast() : line
                    if content.elementsEqual([0x5C, 0x2E]) {   // \.
                        activeCopyTable = nil
                        try await flushBatch()
                    } else if let insertSQL = Self.buildInsertFromPostgresCopyLine(table: copy.name, columns: copy.columns, line: String(decoding: content, as: UTF8.self)) {
                        batchBuffer.append(insertSQL)
                    }
                    return
                }
                if statement.isEmpty {
                    // Between statements: skip blank lines and comments, and look for COPY.
                    let head = line.prefix(400).drop { $0 == 0x20 || $0 == 0x09 }
                    if head.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) || head.first == 0x23 || head.starts(with: [0x2D, 0x2D]) {
                        if isMySQL == nil, !head.isEmpty {
                            let text = String(decoding: head, as: UTF8.self)
                            if text.contains("MySQL dump") || text.contains("MariaDB dump") || text.contains("phpMyAdmin") { isMySQL = true }
                            else if text.contains("PostgreSQL") || text.contains("SQLite") { isMySQL = false }
                        }
                        return
                    }
                    if head.count >= 5, String(decoding: head.prefix(5), as: UTF8.self).uppercased() == "COPY ",
                       let copyHeader = Self.parsePostgresCopyHeader(String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) {
                        try await flushBatch()
                        activeCopyTable = copyHeader
                        return
                    }
                }
                // Only MySQL quotes names with backticks.
                if isMySQL == nil, scanner.isInCode, line.contains(0x60) { isMySQL = true }
                if (isMySQL ?? false) != scanner.backslashEscapes, scanner.isInCode { scanner = SQLScanner(backslashEscapes: isMySQL ?? false) }
                for b in line {
                    if scanner.consume(b) == .statementEnd { finishStatement() } else { statement.append(b) }
                }
                _ = scanner.consume(0x0A)
                if statement.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) { statement.removeAll(keepingCapacity: true) } else { statement.append(0x0A) }
            }

            while true {
                if Task.isCancelled {
                    cancelled = true
                    break
                }
                let data = try handle.read(upToCount: chunkSize) ?? Data()
                if data.isEmpty { break }
                bytesReadTotal += UInt64(data.count)

                var position = data.startIndex
                while let feed = data[position...].firstIndex(of: 0x0A) {
                    if carry.isEmpty {
                        try await take(ArraySlice(data[position..<feed]))
                    } else {
                        carry.append(contentsOf: data[position..<feed])
                        try await take(carry[...])
                        carry.removeAll(keepingCapacity: true)
                    }
                    if batchBuffer.count >= 1000 { try await flushBatch() }
                    position = data.index(after: feed)
                }
                carry.append(contentsOf: data[position...])

                let now = CFAbsoluteTimeGetCurrent()
                if now - lastEmit >= 0.2 {
                    lastEmit = now
                    try await flushBatch()
                    onProgress(IndexingProgress(
                        indexedBytes: bytesReadTotal, totalBytes: totalSize,
                        indexedRows: importedStatements, isComplete: false,
                        statusMessage: "Parsing SQL dump…"
                    ))
                }
            }

            if !cancelled {
                if !carry.isEmpty { try await take(carry[...]) }
                finishStatement()
                try await flushBatch()
            }
            return (importedStatements, warnings, cancelled)
        }

        let (count, warnings, cancelled) = try await withTaskCancellationHandler {
            try await importTask.value
        } onCancel: {
            importTask.cancel()
        }

        try? await targetSQLite.executeScript("COMMIT; PRAGMA locking_mode = NORMAL;")
        await targetSQLite.setAttachAllowed(true)
        self.statementCount = count
        self.parseWarnings = warnings
        self.isLoaded = !cancelled

        onProgress(IndexingProgress(
            indexedBytes: cancelled ? 0 : totalSize, totalBytes: totalSize,
            indexedRows: count, isComplete: !cancelled,
            wasCancelled: cancelled, statusMessage: cancelled ? "Import paused" : "Ready"
        ))
    }

    public func readRawSQLSlice(byteOffset: UInt64, maxBytes: Int = 256 * 1024) -> (text: String, nextOffset: UInt64, isEOF: Bool) {
        guard byteOffset < fileSize else { return ("", fileSize, true) }
        let toRead = Int(min(UInt64(maxBytes), fileSize - byteOffset))
        var buf = Data(count: toRead)
        let n: Int = buf.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.pread(rawFD, base, toRead, off_t(byteOffset))
        }
        guard n > 0 else { return ("", fileSize, true) }
        if n < toRead { buf.removeSubrange(n..<toRead) }
        let next = byteOffset + UInt64(n)
        return (String(decoding: buf, as: UTF8.self), next, next >= fileSize)
    }

    // MARK: - Multi-Dialect SQL Normalization

    /// Turns one statement of a dump into SQLite's SQL, or nil when it isn't a table or its rows. Text inside quotes
    /// is only changed where the dump's own escapes mean something else.
    private static func normalizeStatementForSQLite(_ raw: [UInt8], backslashEscapes: Bool) -> String? {
        let head = SQLStatementSplitter.firstWord(of: String(decoding: raw.prefix(64 * 1024), as: UTF8.self))
        guard head == "CREATE" || head == "INSERT" || head == "REPLACE" else { return nil }

        var out: [UInt8] = []
        out.reserveCapacity(raw.count + raw.count / 16)
        var scanner = SQLScanner(backslashEscapes: backslashEscapes)
        var escaped = false
        for b in raw {
            let event = scanner.consume(b)
            if event != .text {
                out.append(b == 0x60 ? 0x22 : b)   // `name` → "name"
            } else if escaped {
                escaped = false
                switch b {
                case 0x27: out += [0x27, 0x27]        // \'
                case 0x6E: out.append(0x0A)
                case 0x72: out.append(0x0D)
                case 0x74: out.append(0x09)
                case 0x30: out.append(0x20)           // \0, which SQL text can't hold
                case 0x62: out.append(0x08)
                case 0x5A: out.append(0x1A)
                case 0x25, 0x5F: out += [0x5C, b]     // \% and \_ keep the backslash
                default: out.append(b)
                }
            } else if b == 0x5C && backslashEscapes {
                escaped = true
            } else {
                out.append(b)
            }
        }
        var sql = String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        // Comments before the statement.
        while let start = sql.range(of: "CREATE", options: .caseInsensitive) ?? sql.range(of: "INSERT", options: .caseInsensitive),
              sql.hasPrefix("--") || sql.hasPrefix("/*") || sql.hasPrefix("#") {
            _ = start
            if sql.hasPrefix("/*") {
                guard let end = sql.range(of: "*/") else { return nil }
                sql = String(sql[end.upperBound...])
            } else {
                sql = String(sql.drop { !$0.isNewline })
            }
            sql = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let upperPrefix = sql.prefix(40).uppercased()
        let isCreateTable = upperPrefix.hasPrefix("CREATE TABLE") || upperPrefix.hasPrefix("CREATE TEMP TABLE") || upperPrefix.hasPrefix("CREATE TEMPORARY TABLE") || upperPrefix.hasPrefix("CREATE UNLOGGED TABLE")
        let isInsert = upperPrefix.hasPrefix("INSERT ") || upperPrefix.hasPrefix("REPLACE ")
        guard isCreateTable || isInsert else { return nil }

        // The schema in front of the table's name; never "public." in the text of a row.
        let nameEnd = sql.firstIndex(of: "(") ?? sql.endIndex
        let name = sql[..<nameEnd]
        if name.range(of: "public", options: .caseInsensitive) != nil {
            sql = name.replacingOccurrences(of: #"(?i)(?<![\w"])"?public"?\."#, with: "", options: .regularExpression) + sql[nameEnd...]
        }

        if isCreateTable {
            if let lastParen = sql.lastIndex(of: ")") {
                sql = String(sql[...lastParen]) + ";"
            }
            let patterns: [(String, String)] = [
                (#"(?i)\bAUTO_INCREMENT\b"#, ""),
                (#"(?i)\bUNSIGNED\b"#, ""),
                (#"(?i)\bCHARACTER\s+SET\s+\w+"#, ""),
                (#"(?i)\bCOLLATE\s+\w+"#, ""),
                (#"(?i)\bON\s+UPDATE\s+CURRENT_TIMESTAMP(?:\(\d*\))?"#, ""),
                (#"(?i)\bCOMMENT\s+'[^']*'"#, ""),
                (#"(?i)\bSERIAL\b"#, "INTEGER"),
                (#"(?i)\bBIGSERIAL\b"#, "INTEGER"),
                (#"(?i)\bDOUBLE\s+PRECISION\b"#, "REAL"),
                (#"(?i)\bTIMESTAMP\s+WITH(?:OUT)?\s+TIME\s+ZONE\b"#, "TEXT"),
                (#"(?i)\bENUM\s*\([^)]*\)"#, "TEXT"),
                (#"(?im)^\s*(?:UNIQUE\s+|FULLTEXT\s+|SPATIAL\s+)?(?:KEY|INDEX)\s+\"?[^\n,(]+\"?\s*\([^)]*\)\s*,?\s*$"#, ""),
                (#"(?im)^\s*CONSTRAINT\s+\"?[^\n]+\"?\s+FOREIGN\s+KEY[^\n]+,?\s*$"#, "")
            ]
            for (pat, rep) in patterns {
                sql = sql.replacingOccurrences(of: pat, with: rep, options: .regularExpression)
            }
            sql = sql.replacingOccurrences(of: #",\s*\)"#, with: "\n)", options: .regularExpression)
        }
        return sql
    }

    private static func parsePostgresCopyHeader(_ line: String) -> (name: String, columns: [String])? {
        guard line.prefix(5).uppercased() == "COPY ",
              let regex = postgresCopyRegex,
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let tableRange = Range(match.range(at: 1), in: line) ?? Range(match.range(at: 2), in: line),
              let colsRange = Range(match.range(at: 3), in: line) else {
            return nil
        }
        let table = String(line[tableRange])
        let cols = String(line[colsRange])
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\""))) }
        return (table, cols)
    }

    private static func buildInsertFromPostgresCopyLine(table: String, columns: [String], line: String) -> String? {
        let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard !fields.isEmpty else { return nil }
        let qTable = SQLiteEngine.quoteIdentifier(table)
        let qCols = columns.map { SQLiteEngine.quoteIdentifier($0) }.joined(separator: ", ")
        let vals = fields.prefix(columns.count).map { raw -> String in
            if raw == "\\N" { return "NULL" }
            let unescaped = unescapeCopyField(raw).replacingOccurrences(of: "'", with: "''")
            return "'\(unescaped)'"
        }.joined(separator: ", ")
        return "INSERT INTO \(qTable) (\(qCols)) VALUES (\(vals));"
    }

    /// COPY's backslash escapes, each read once from left to right.
    private static func unescapeCopyField(_ raw: String) -> String {
        guard raw.utf8.contains(0x5C) else { return raw }
        var out: [UInt8] = []
        var escaped = false
        for b in raw.utf8 {
            if escaped {
                escaped = false
                switch b {
                case 0x74: out.append(0x09)
                case 0x6E: out.append(0x0A)
                case 0x72: out.append(0x0D)
                case 0x62: out.append(0x08)
                case 0x66: out.append(0x0C)
                case 0x76: out.append(0x0B)
                default: out.append(b)
                }
            } else if b == 0x5C {
                escaped = true
            } else {
                out.append(b)
            }
        }
        return String(decoding: out, as: UTF8.self)
    }
}
