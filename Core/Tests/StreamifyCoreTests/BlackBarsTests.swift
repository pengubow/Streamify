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
        for seed in 0..<4 { look(&bars, top: 46, is10Bit: is10Bit, seed: seed) }
        #expect(bars.size == .none)
        look(&bars, top: 46, is10Bit: is10Bit, seed: 4)
        #expect((46...50).contains(bars.size.vertical) && bars.size.horizontal == 0)

        var old = BlackBars()
        for seed in 0..<5 { look(&old, side: 80, is10Bit: is10Bit, seed: seed) }
        #expect((80...84).contains(old.size.horizontal) && old.size.vertical == 0)
    }

    @Test func leavesPictureAlone() {
        var full = BlackBars()
        for seed in 0..<10 { look(&full, seed: seed) }
        #expect(full.size == .none)

        // A black screen says nothing, and in the dark the edge is somewhere else every time.
        var dark = BlackBars()
        for seed in 0..<10 { look(&dark, level: 14...20, seed: seed) }
        for seed in 0..<10 { look(&dark, top: 20 + seed * 5, bottom: 70 - seed * 4, seed: seed) }
        #expect(dark.size == .none)
    }

    @Test func followsChangesOfTheFormat() {
        var bars = BlackBars()
        for seed in 0..<8 { look(&bars, top: 46, seed: seed) }
        #expect(bars.size.vertical > 0)
        look(&bars, seed: 8)
        #expect(bars.size.vertical == 0)
        // Like after the logo at the beginning, which often fills the whole frame.
        for seed in 9..<69 { look(&bars, top: 46, seed: seed) }
        #expect(bars.size.vertical > 0)
    }
}
