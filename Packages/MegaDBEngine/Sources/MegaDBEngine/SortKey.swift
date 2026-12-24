import Foundation

/// A cell's place in a sorted column: blanks, then numbers by value, then text the way Finder orders names.
/// Worked out once per row, because comparing the text of numbers is slow and puts 1.5 before 1.25.
enum SortKey: Sendable {
    case blank
    case number(Double)
    case text(String)

    init(_ cell: CellValue) {
        switch cell {
        case .null: self = .blank
        case .integer(let v): self = .number(Double(v))
        case .real(let v): self = v.isNaN ? .text("NaN") : .number(v)
        case .boolean(let v): self = .number(v ? 1 : 0)
        case .string(let s): self = Self.key(for: s)
        case .blob: self = .text(cell.rawStringValue)
        }
    }

    private static func key(for s: String) -> SortKey {
        guard let first = s.utf8.first(where: { $0 != 0x20 && $0 != 0x09 }) else { return .blank }
        // Only text that starts like a number is worth parsing; "nan" and "inf" stay words.
        guard (first >= 0x30 && first <= 0x39) || first == 0x2D || first == 0x2B || first == 0x2E else { return .text(s) }
        if let n = Double(s) ?? Double(s.trimmingCharacters(in: .whitespaces)), n.isFinite { return .number(n) }
        return .text(s)
    }

    private var rank: Int {
        switch self {
        case .blank: 0
        case .number: 1
        case .text: 2
        }
    }

    func compare(_ other: SortKey) -> ComparisonResult {
        switch (self, other) {
        case (.number(let a), .number(let b)): return a < b ? .orderedAscending : (a > b ? .orderedDescending : .orderedSame)
        case (.text(let a), .text(let b)): return a.localizedStandardCompare(b)
        default: return rank < other.rank ? .orderedAscending : (rank > other.rank ? .orderedDescending : .orderedSame)
        }
    }

    /// Sorts rows by key. Rows with equal keys keep their order in the file.
    static func sort<Row: Comparable>(_ rows: inout [(row: Row, key: SortKey)], ascending: Bool) {
        rows.sort { a, b in
            switch a.key.compare(b.key) {
            case .orderedAscending: ascending
            case .orderedDescending: !ascending
            case .orderedSame: a.row < b.row
            }
        }
    }
}
