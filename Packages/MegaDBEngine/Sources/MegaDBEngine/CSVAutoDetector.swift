import Foundation

/// Auto-detects encoding, delimiter, quote character, and header row from the leading sample bytes of a delimited file.
public enum CSVAutoDetector {
    public static func detect(sampleData: Data, fileExtension: String) -> CSVParseOptions {
        let (encoding, bomLength) = detectEncoding(sampleData)
        let workingData = sampleData.dropFirst(bomLength)

        // Convert sample to UTF-8 text for delimiter & header analysis
        let sampleText: String
        if let decoded = String(data: workingData, encoding: encoding.stringEncoding) {
            sampleText = decoded
        } else {
            sampleText = String(decoding: workingData, as: UTF8.self)
        }

        let lines = sampleText
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .prefix(25)
            .map(String.init)

        let delimiter = detectDelimiter(lines: lines, fileExtension: fileExtension)
        let quote: UInt8 = UInt8(ascii: "\"")
        let hasHeader = detectHeaderRow(lines: lines, delimiter: delimiter, quote: quote)

        return CSVParseOptions(
            delimiter: delimiter,
            quote: quote,
            hasHeaderRow: hasHeader,
            encoding: encoding
        )
    }

    public static func detectEncoding(_ data: Data) -> (TextEncodingOption, Int) {
        let bytes = Array(data.prefix(4))
        if bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF {
            return (.utf8, 3)
        }
        if bytes.count >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE {
            return (.utf16LittleEndian, 2)
        }
        if bytes.count >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF {
            return (.utf16BigEndian, 2)
        }

        // Check for NUL bytes indicating UTF-16 without BOM
        let probe = data.prefix(2048)
        if probe.count >= 4 {
            var evenNulls = 0
            var oddNulls = 0
            for (idx, b) in probe.enumerated() where b == 0 {
                if idx % 2 == 0 { evenNulls += 1 } else { oddNulls += 1 }
            }
            if oddNulls > probe.count / 6 && evenNulls < oddNulls / 4 {
                return (.utf16LittleEndian, 0)
            }
            if evenNulls > probe.count / 6 && oddNulls < evenNulls / 4 {
                return (.utf16BigEndian, 0)
            }
        }

        // Strict UTF-8 check on safe prefix (avoid slicing inside a multibyte code point)
        let safePrefix = trimIncompleteUTF8Tail(data.prefix(16384))
        if String(data: safePrefix, encoding: .utf8) != nil {
            return (.utf8, 0)
        }
        return (.windowsCP1252, 0)
    }

    private static func trimIncompleteUTF8Tail(_ data: Data) -> Data {
        guard !data.isEmpty else { return data }
        var end = data.count
        var checked = 0
        while end > 0 && checked < 4 {
            let b = data[data.index(data.startIndex, offsetBy: end - 1)]
            if (b & 0x80) == 0 {
                break // ASCII byte
            }
            end -= 1
            checked += 1
            if (b & 0xC0) == 0xC0 {
                break // Dropped the leading multibyte starter
            }
        }
        return data.prefix(end)
    }

    private static func detectDelimiter(lines: [String], fileExtension: String) -> UInt8 {
        if fileExtension.lowercased() == "tsv" || fileExtension.lowercased() == "tab" {
            return UInt8(ascii: "\t")
        }
        if fileExtension.lowercased() == "psv" {
            return UInt8(ascii: "|")
        }

        let candidates: [UInt8] = [
            UInt8(ascii: ","),
            UInt8(ascii: "\t"),
            UInt8(ascii: ";"),
            UInt8(ascii: "|")
        ]

        guard !lines.isEmpty else { return UInt8(ascii: ",") }

        var bestDelimiter: UInt8 = UInt8(ascii: ",")
        var bestScore: Double = -1.0

        for candidate in candidates {
            let counts = lines.map { countUnquotedOccurrences(in: $0, delimiter: candidate) }
            let nonZero = counts.filter { $0 > 0 }
            guard !nonZero.isEmpty else { continue }

            let mean = Double(counts.reduce(0, +)) / Double(counts.count)
            let variance = counts.reduce(0.0) { acc, c in
                let d = Double(c) - mean
                return acc + d * d
            } / Double(counts.count)
            let consistency = 1.0 / (1.0 + variance)
            let coverage = Double(nonZero.count) / Double(counts.count)
            let commaTieBreak = candidate == UInt8(ascii: ",") ? 0.05 : 0.0
            let score = consistency * coverage * min(mean, 20.0) + commaTieBreak

            if score > bestScore {
                bestScore = score
                bestDelimiter = candidate
            }
        }
        return bestDelimiter
    }

    private static func countUnquotedOccurrences(in line: String, delimiter: UInt8) -> Int {
        var inQuotes = false
        var count = 0
        let quote = UInt8(ascii: "\"")
        for b in line.utf8 {
            if b == quote {
                inQuotes.toggle()
            } else if b == delimiter && !inQuotes {
                count += 1
            }
        }
        return count
    }

    private static func detectHeaderRow(lines: [String], delimiter: UInt8, quote: UInt8) -> Bool {
        guard lines.count >= 2 else { return true }
        let firstFields = CSVLineParser.parseLine(Data(lines[0].utf8), delimiter: delimiter, quote: quote, encoding: .utf8)
        let secondFields = CSVLineParser.parseLine(Data(lines[1].utf8), delimiter: delimiter, quote: quote, encoding: .utf8)

        guard !firstFields.isEmpty else { return true }

        // If first row has any numeric-only values whereas header names are usually identifiers/text, check ratio
        let firstNumericCount = firstFields.filter { Double($0.trimmingCharacters(in: .whitespaces)) != nil }.count
        let secondNumericCount = secondFields.filter { Double($0.trimmingCharacters(in: .whitespaces)) != nil }.count

        if firstNumericCount == 0 && secondNumericCount > 0 {
            return true
        }
        if firstNumericCount == firstFields.count && firstFields.count > 1 {
            return false
        }
        // Check uniqueness and reasonable identifier length
        let uniqueFirst = Set(firstFields.map { $0.trimmingCharacters(in: .whitespaces) })
        let allShort = firstFields.allSatisfy { $0.count <= 80 }
        return uniqueFirst.count == firstFields.count && allShort
    }
}

/// Fast RFC 4180 byte-level CSV record parser.
public enum CSVLineParser {
    public static func parseLine(
        _ data: Data,
        delimiter: UInt8,
        quote: UInt8,
        encoding: TextEncodingOption
    ) -> [String] {
        // For UTF-16 files, decode chunk to UTF-8 first so delimiter & quote matching is byte-uniform.
        let bytes: [UInt8]
        if encoding == .utf16LittleEndian || encoding == .utf16BigEndian {
            let text = String(data: data, encoding: encoding.stringEncoding) ?? String(decoding: data, as: UTF8.self)
            bytes = Array(text.utf8)
        } else {
            bytes = Array(data)
        }

        // Strip trailing CR / LF
        var end = bytes.count
        while end > 0 && (bytes[end - 1] == 0x0A || bytes[end - 1] == 0x0D) {
            end -= 1
        }
        if end == 0 { return [] }

        var fields: [String] = []
        fields.reserveCapacity(16)

        var current: [UInt8] = []
        current.reserveCapacity(64)
        var inQuotes = false
        var i = 0

        while i < end {
            let b = bytes[i]
            if inQuotes {
                if b == quote {
                    if i + 1 < end && bytes[i + 1] == quote {
                        current.append(quote)
                        i += 2
                    } else {
                        inQuotes = false
                        i += 1
                    }
                } else {
                    current.append(b)
                    i += 1
                }
            } else {
                if b == quote && current.isEmpty {
                    inQuotes = true
                    i += 1
                } else if b == delimiter {
                    fields.append(decodeField(current, encoding: encoding))
                    current.removeAll(keepingCapacity: true)
                    i += 1
                } else {
                    current.append(b)
                    i += 1
                }
            }
        }
        fields.append(decodeField(current, encoding: encoding))
        return fields
    }

    private static func decodeField(_ bytes: [UInt8], encoding: TextEncodingOption) -> String {
        if bytes.isEmpty { return "" }
        if encoding == .utf8 || encoding == .utf16LittleEndian || encoding == .utf16BigEndian {
            return String(decoding: bytes, as: UTF8.self)
        }
        return String(data: Data(bytes), encoding: encoding.stringEncoding)
            ?? String(decoding: bytes, as: UTF8.self)
    }
}
