import Foundation

/// A person's avatar: a pixel sunrise drawn from their name, so the same name always gets
/// the same one. Changing any number here changes everybody's avatar.
public struct SunriseAvatar: Sendable {
    public enum Tone: Character, Sendable { case ink = "i", muted = "m", stone = "t", sand = "a", bone = "b", sun = "S" }
    /// The grid is this many cells wide and high.
    public static let size = 26

    /// Row by row, from the top left.
    public let cells: [Tone]

    /// Sky, the sky's dithered second tone, land.
    private static let palettes: [(sky: Tone, haze: Tone, land: Tone)] = [
        (.ink, .muted, .stone), (.stone, .sand, .ink), (.sand, .stone, .muted),
        (.muted, .stone, .ink), (.bone, .sand, .ink), (.ink, .muted, .bone),
    ]
    private static let bayer: [[Double]] = [[0, 8, 2, 10], [12, 4, 14, 6], [3, 11, 1, 9], [15, 7, 13, 5]]
    private static let skyline: [Double] = [0, 3, 3, 7, 7, 2, 5, 5, 0, 0, 4, 4, 1]

    public init(name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        func pick(_ trait: UInt32, _ count: Int) -> Int { Int(Self.hash(name, seed: trait) % UInt32(count)) }

        let palette = Self.palettes[pick(1, 6)]
        let sunX = [7.0, 13, 19][pick(2, 3)]
        let style = pick(8, 4)
        // A ring needs more room to read as a sun.
        let radius = (style == 2 ? [6.8, 7.8, 8.6] : [5.2, 6.8, 8.6])[pick(3, 3)]
        let horizon = [17.0, 19][pick(4, 2)]
        let rise = [0.1, 0.6, 1.2][pick(5, 3)]
        let land = pick(6, 8), sky = pick(7, 4)
        let onRight = sunX > 13

        /// Where the land starts in a column.
        func top(_ x: Double) -> Double {
            switch land {
            case 1: horizon - 1 - 3 * sin(x / 26 * 6.3 + 1) // hills
            case 2: min(horizon + 1, horizon - 10 + abs(x - (onRight ? 5 : 20)) * 1.1) // one peak
            case 3: horizon + 4 - (onRight ? 25 - x : x) * 0.36 // slope
            case 4: horizon - Self.skyline[Int(x) / 2] // city
            case 5: horizon - max(0, 7 - abs(x.truncatingRemainder(dividingBy: 9) - 4) * 2.6) // pines
            case 7: horizon + 1 - max(0, 8 - abs(x - 6) * 1.2, 6 - abs(x - 18) * 0.9) // two peaks
            default: horizon // 0 and 6: sea
            }
        }
        // The sun always clears the land by more than half of itself.
        let sunY = max(radius - 1, min(horizon - radius * rise, top(sunX) - radius * 0.3))

        func tone(_ column: Int, _ row: Int) -> Tone {
            let (x, y) = (Double(column), Double(row))
            if y >= top(x) {
                let depth = row - Int(horizon)
                if land == 0 { return depth % 3 < 2 ? palette.land : palette.sky } // the logo's lines
                if land == 6, depth % 2 == 1, abs(x + 0.5 - sunX) < radius - Double(depth) * 0.6 { return .sun } // reflection
                return palette.land
            }
            let distance = hypot(x + 0.5 - sunX, y + 0.5 - sunY)
            if distance < radius {
                if style == 1, y > sunY, (row - Int((sunY + 0.5).rounded(.down))) % 3 == 1 { return palette.sky } // striped
                if style == 2, distance < radius - 2.6 { return palette.sky } // ring
                return .sun
            }
            let haze = [y / horizon * 0.75, 0.95 - y / horizon * 1.05, 1.2 - (distance - radius) / 8, 0][sky]
            return haze * 16 > Self.bayer[row % 4][column % 4] + 0.5 ? palette.haze : palette.sky
        }
        cells = (0..<Self.size * Self.size).map { tone($0 % Self.size, $0 / Self.size) }
    }

    /// FNV-1a with a final mix. Swift's own hash changes at every launch.
    private static func hash(_ text: String, seed: UInt32) -> UInt32 {
        var hash: UInt32 = 2_166_136_261 ^ (seed &* 2_654_435_761)
        for scalar in text.unicodeScalars { hash = (hash ^ scalar.value) &* 16_777_619 }
        hash ^= hash >> 15
        hash = hash &* 2_246_822_507
        return hash ^ (hash >> 13)
    }
}
