import CoreGraphics
import SM768Protocol
import Testing
@testable import DisplayCore

@Suite struct TileMapTests {
    let width = 1920, height = 1080

    func map(_ rects: CGRect...) -> TileMap {
        var map = TileMap(width: width, height: height)
        rects.forEach { map.insert($0) }
        return map
    }

    @Test func fullScreenIsOneRectangle() {
        var map = TileMap(width: width, height: height)
        map.insertAll()
        #expect(map.rects() == [PixelRect(x: 0, y: 0, width: 1920, height: 1080)])
    }

    @Test func bottomEdgeIsClippedToTheScreen() {
        // 1080 is not a multiple of 16, so the last row of tiles is short.
        #expect(map(CGRect(x: 1919, y: 1079, width: 1, height: 1)).rects() == [PixelRect(x: 1856, y: 1072, width: 64, height: 8)])
    }

    @Test func farApartChangesStaySeparate() {
        #expect(map(CGRect(x: 0, y: 0, width: 10, height: 10), CGRect(x: 1800, y: 0, width: 10, height: 10)).rects().count == 2)
    }

    @Test func offScreenAndEmptyChangesAreIgnored() {
        #expect(map(CGRect(x: 5000, y: 0, width: 10, height: 10), .zero, CGRect(x: -50, y: -50, width: 20, height: 20)).isEmpty)
    }

    @Test func rectanglesCoverEveryChangeOnceAndSuitTheDongle() {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            var map = TileMap(width: width, height: height)
            for _ in 0..<Int.random(in: 1...12, using: &random) {
                map.insert(CGRect(x: .random(in: 0..<1900), y: .random(in: 0..<1070), width: .random(in: 1..<400), height: .random(in: 1..<200)))
            }
            let rects = map.rects()
            #expect(rects.count <= TileMap.maxRects)
            var covered = TileMap(width: width, height: height)
            for rect in rects {
                #expect(rect.x % 16 == 0 && rect.width % 16 == 0 && rect.x + rect.width <= width && rect.y + rect.height <= height)
                for row in rect.y / 16..<(rect.y + rect.height + 15) / 16 {
                    for column in rect.x / 64..<(rect.x + rect.width + 63) / 64 {
                        #expect(!covered.contains(column: column, row: row), "tile sent twice")
                        covered.insert(column: column, row: row)
                    }
                }
            }
            for row in map.rows.indices { #expect(map.rows[row] & ~covered.rows[row] == 0, "a change was missed") }
        }
    }
}
