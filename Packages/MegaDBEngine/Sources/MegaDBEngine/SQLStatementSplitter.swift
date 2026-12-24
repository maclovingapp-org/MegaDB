import Foundation

/// Splits SQL text into statements at semicolons outside strings, quoted names and comments.
enum SQLStatementSplitter {
    static func split(_ sql: String) -> [String] {
        var scanner = SQLScanner(backslashEscapes: false)
        var statements: [String] = []
        var bytes = Array(sql.utf8)
        bytes.append(0x0A)
        var start = 0
        for (i, b) in bytes.enumerated() where scanner.consume(b) == .statementEnd {
            statements.append(String(decoding: bytes[start..<i], as: UTF8.self))
            start = i + 1
        }
        statements.append(String(decoding: bytes[start..<(bytes.count - 1)], as: UTF8.self))
        return statements
    }

    /// The first keyword in capitals, past white space, comments and opening brackets. Empty when there is none.
    static func firstWord(of sql: String) -> String {
        var rest = sql[...]
        while true {
            rest = rest.drop { $0.isWhitespace || $0 == "(" }
            if rest.hasPrefix("--") || rest.hasPrefix("#") { rest = rest.drop { !$0.isNewline } }
            else if rest.hasPrefix("/*") {
                guard let end = rest.range(of: "*/") else { return "" }
                rest = rest[end.upperBound...]
            }
            else { break }
        }
        return rest.prefix { $0.isLetter }.uppercased()
    }
}

/// Follows SQL text byte by byte: strings, quoted names and comments. Bytes, because every character that matters is
/// ASCII and never part of a longer UTF-8 character.
struct SQLScanner {
    enum Event { case code, text, statementEnd }
    private enum State { case code, single, double, backtick, lineComment, blockComment }

    /// MySQL reads \\' in a string as a quote; standard SQL reads a backslash as itself.
    let backslashEscapes: Bool
    private var state = State.code
    private var previous: UInt8 = 0
    private var escaped = false

    init(backslashEscapes: Bool) { self.backslashEscapes = backslashEscapes }

    var isInCode: Bool { state == .code }

    /// `.code` for bytes outside strings and comments, the quote characters included; `.text` for the others.
    mutating func consume(_ b: UInt8) -> Event {
        defer { previous = b }
        switch state {
        case .code:
            switch b {
            case 0x27: state = .single
            case 0x22: state = .double
            case 0x60: state = .backtick
            case 0x2D where previous == 0x2D: state = .lineComment
            case 0x2A where previous == 0x2F:
                state = .blockComment
                previous = 0
                defer { previous = 0 }
                return .code
            case 0x3B: return .statementEnd
            default: break
            }
            return .code
        case .single, .double:
            if escaped { escaped = false; return .text }
            if b == 0x5C && backslashEscapes { escaped = true; return .text }
            // A doubled quote closes and opens again, which comes to the same.
            if b == (state == .single ? 0x27 : 0x22) { state = .code; return .code }
            return .text
        case .backtick:
            if b == 0x60 { state = .code; return .code }
            return .text
        case .lineComment:
            if b == 0x0A { state = .code }
            return .text
        case .blockComment:
            if b == 0x2F && previous == 0x2A { state = .code }
            return .text
        }
    }
}
