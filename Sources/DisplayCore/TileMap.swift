import CoreGraphics
import SM768Protocol

/// Which parts of the screen need sending, on a grid of 64x16 pixel tiles.
///
/// Tiles keep every packet 16-pixel aligned for the dongle's copy engine. They
/// also keep packet lengths off multiples of 1024 bytes, where USB would need an
/// extra empty packet to mark the end.
struct TileMap {
    static let tileWidth = 64
    static let tileHeight = 16
    /// Sending a few unchanged tiles costs less than starting another packet.
    static let mergeGap = 4
    /// Past this many pieces, one bounding rectangle is cheaper.
    static let maxRects = 32

    let width: Int
    let height: Int
    let columns: Int
    /// One bit per column.
    private(set) var rows: [UInt64]

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        columns = (width + Self.tileWidth - 1) / Self.tileWidth
        precondition(columns <= 64, "screen too wide for one 64-bit row")
        rows = Array(repeating: 0, count: (height + Self.tileHeight - 1) / Self.tileHeight)
    }

    var isEmpty: Bool { rows.allSatisfy { $0 == 0 } }
    /// Marked tiles, and all of them.
    var count: Int { rows.reduce(0) { $0 + $1.nonzeroBitCount } }
    var total: Int { rows.count * columns }

    private static func mask(_ first: Int, _ last: Int) -> UInt64 {
        (UInt64.max >> UInt64(63 - (last - first))) << UInt64(first)
    }

    mutating func insertAll() {
        rows = Array(repeating: Self.mask(0, columns - 1), count: rows.count)
    }

    mutating func insert(_ rect: CGRect) {
        let clipped = rect.integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !clipped.isEmpty else { return }
        let mask = Self.mask(Int(clipped.minX) / Self.tileWidth, (Int(clipped.maxX) - 1) / Self.tileWidth)
        for row in Int(clipped.minY) / Self.tileHeight...(Int(clipped.maxY) - 1) / Self.tileHeight { rows[row] |= mask }
    }

    mutating func insert(column: Int, row: Int) { rows[row] |= 1 << UInt64(column) }

    func contains(column: Int, row: Int) -> Bool { rows[row] & (1 << UInt64(column)) != 0 }

    mutating func formUnion(_ other: TileMap) {
        for row in rows.indices { rows[row] |= other.rows[row] }
    }

    /// The marked tiles that pass `test`.
    func filter(_ test: (PixelRect) -> Bool) -> TileMap {
        var result = TileMap(width: width, height: height)
        for row in rows.indices where rows[row] != 0 {
            for column in 0..<columns where contains(column: column, row: row) && test(rect(columns: column...column, rows: row...row)) {
                result.insert(column: column, row: row)
            }
        }
        return result
    }

    func rect(columns range: ClosedRange<Int>, rows rowRange: ClosedRange<Int>) -> PixelRect {
        let x = range.lowerBound * Self.tileWidth
        let y = rowRange.lowerBound * Self.tileHeight
        return PixelRect(
            x: x, y: y,
            width: min((range.upperBound + 1) * Self.tileWidth, width) - x,
            height: min((rowRange.upperBound + 1) * Self.tileHeight, height) - y
        )
    }

    /// Rectangles that together cover every marked tile, without overlaps.
    func rects() -> [PixelRect] {
        var result: [PixelRect] = []
        var open: [(run: ClosedRange<Int>, firstRow: Int)] = []
        for row in 0...rows.count {
            let runs = row < rows.count ? Self.runs(in: rows[row]) : []
            result += open.filter { !runs.contains($0.run) }.map { rect(columns: $0.run, rows: $0.firstRow...(row - 1)) }
            open = runs.map { run in open.first { $0.run == run } ?? (run, row) }
        }
        guard result.count > Self.maxRects else { return result }
        let all = rows.reduce(0, |)
        let marked = rows.indices.filter { rows[$0] != 0 }
        return [rect(columns: all.trailingZeroBitCount...(63 - all.leadingZeroBitCount), rows: marked.first!...marked.last!)]
    }

    private static func runs(in bits: UInt64) -> [ClosedRange<Int>] {
        var runs: [ClosedRange<Int>] = []
        var rest = bits
        while rest != 0 {
            let first = rest.trailingZeroBitCount
            let length = (~(rest >> UInt64(first))).trailingZeroBitCount
            let last = first + length - 1
            rest &= ~mask(first, last)
            if let previous = runs.last, first - previous.upperBound - 1 <= mergeGap {
                runs[runs.count - 1] = previous.lowerBound...last
            } else {
                runs.append(first...last)
            }
        }
        return runs
    }
}
