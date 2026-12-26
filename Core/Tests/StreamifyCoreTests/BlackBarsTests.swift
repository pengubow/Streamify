import Foundation
import Testing
@testable import StreamifyCore

@Suite struct BlackBarsTests {
    /// A noisy picture with black bars, the way a decoder has it in memory.
    private func look(_ bars: inout BlackBars, top: Int = 0, bottom: Int? = nil, side: Int = 0, is10Bit: Bool = false, level: ClosedRange<UInt8> = 40...200, seed: Int) {
        let width = 640, height = 360, size = is10Bit ? 2 : 1, row = width * size + 32
        var random = Noise(state: UInt64(seed + 1))
        var data = [UInt8](repeating: 0, count: row * height)
        for y in 0..<height {
            for x in 0..<width {
                let isPicture = y >= top && y < height - (bottom ?? top) && x >= side && x < width - side
                data[y * row + x * size + size - 1] = isPicture ? .random(in: level, using: &random) : .random(in: 15...18, using: &random)
            }
        }
        data.withUnsafeBytes { bars.look(at: .init(start: $0.baseAddress!, width: width, height: height, bytesPerRow: row, bytesPerPixel: size)) }
    }

    private struct Noise: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            return value ^ (value >> 31)
        }
    }

    @Test(arguments: [false, true]) func findsBars(is10Bit: Bool) {
        var bars = BlackBars()
        for seed in 0..<7 { look(&bars, top: 46, is10Bit: is10Bit, seed: seed) }
        #expect(bars.edges == .none)
        look(&bars, top: 46, is10Bit: is10Bit, seed: 7)
        #expect(bars.edges == .init(top: 48, bottom: 48))

        var old = BlackBars()
        for seed in 0..<8 { look(&old, side: 80, is10Bit: is10Bit, seed: seed) }
        #expect(old.edges == .init(left: 82, right: 82))
    }

    @Test func findsUnevenBars() {
        var bars = BlackBars()
        for seed in 0..<8 { look(&bars, top: 44, bottom: 48, seed: seed) }
        #expect(bars.edges == .init(top: 46, bottom: 50))

        // Only one line at the top.
        var single = BlackBars()
        for seed in 0..<59 { look(&single, top: 6, bottom: 0, seed: seed) }
        #expect(single.edges == .none)
        look(&single, top: 6, bottom: 0, seed: 59)
        #expect(single.edges == .init(top: 8))
    }

    @Test func leavesPictureAlone() {
        var full = BlackBars()
        for seed in 0..<10 { look(&full, seed: seed) }
        #expect(full.edges == .none)

        // A black screen says nothing, and in the dark the edge is somewhere else every time.
        var dark = BlackBars()
        for seed in 0..<10 { look(&dark, level: 14...20, seed: seed) }
        #expect(dark.seen == [nil, nil, nil, nil])
        for seed in 0..<12 { look(&dark, top: 20 + seed * 5, bottom: 75 - seed * 4, seed: seed) }
        #expect(dark.edges == .none)
    }

    @Test func followsChangesOfTheFormat() {
        var bars = BlackBars()
        // The logo at the beginning often fills the whole frame.
        for seed in 0..<6 { look(&bars, seed: seed) }
        for seed in 6..<14 { look(&bars, top: 46, seed: seed) }
        #expect(bars.edges == .init(top: 48, bottom: 48))
        look(&bars, seed: 14)
        #expect(bars.edges == .none)
        // From then on it takes half a minute.
        for seed in 15..<74 { look(&bars, top: 46, seed: seed) }
        #expect(bars.edges == .none)
        for seed in 74..<76 { look(&bars, top: 46, seed: seed) }
        #expect(bars.edges == .init(top: 48, bottom: 48))
    }
}
