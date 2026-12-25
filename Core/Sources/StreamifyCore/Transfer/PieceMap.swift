import Foundation

/// Which parts of a file are on disk. The file is split into 512 KB pieces, and a piece that is
/// still arriving remembers how far it got, so it can be read early and continued later.
struct PieceMap {
    private enum State: UInt8 {
        case missing, claimed, done
    }

    static let pieceSize: Int64 = 512 << 10

    let size: Int64
    private var states: [State]
    private var filled: [Int: Int64] = [:]
    private(set) var doneBytes: Int64 = 0

    init(size: Int64, bitmap: Data? = nil) {
        self.size = size
        let count = Int((size + Self.pieceSize - 1) / Self.pieceSize)
        states = Array(repeating: .missing, count: count)
        guard let bitmap = bitmap.map({ [UInt8]($0) }), bitmap.count == (count + 7) / 8 else { return }
        for piece in 0..<count where bitmap[piece / 8] & (1 << (piece % 8)) != 0 {
            states[piece] = .done
            doneBytes += length(of: piece)
        }
    }

    var bitmap: Data {
        var bytes = [UInt8](repeating: 0, count: (states.count + 7) / 8)
        for piece in states.indices where states[piece] == .done { bytes[piece / 8] |= 1 << (piece % 8) }
        return Data(bytes)
    }

    var isComplete: Bool { doneBytes == size }
    var receivedBytes: Int64 { doneBytes + filled.values.reduce(0, +) }

    private func start(of piece: Int) -> Int64 { Int64(piece) * Self.pieceSize }
    private func end(of piece: Int) -> Int64 { min(size, start(of: piece) + Self.pieceSize) }
    private func length(of piece: Int) -> Int64 { end(of: piece) - start(of: piece) }

    private func pieces(in range: Range<Int64>) -> Range<Int> {
        guard !range.isEmpty else { return 0..<0 }
        return Int(range.lowerBound / Self.pieceSize)..<Int((range.upperBound - 1) / Self.pieceSize) + 1
    }

    /// How many bytes can be read in one go from `offset`, up to `limit`.
    func available(from offset: Int64, limit: Int64) -> Int64 {
        var end = offset
        let wanted = min(size, offset + limit)
        while end < wanted {
            let piece = Int(end / Self.pieceSize)
            guard states[piece] == .done else {
                end = max(end, start(of: piece) + (filled[piece] ?? 0))
                break
            }
            end = self.end(of: piece)
        }
        return min(end, wanted) - offset
    }

    /// Reserves the first missing stretch in `window`. `maxLength` gets the position it starts at.
    mutating func claim(in window: Range<Int64>, maxLength: (Int64) -> Int64) -> Range<Int64>? {
        let window = window.clamped(to: 0..<size)
        guard let first = pieces(in: window).first(where: { states[$0] == .missing }) else { return nil }
        var last = first
        let maxLength = maxLength(start(of: first))
        states[first] = .claimed
        while last + 1 < states.count, states[last + 1] == .missing, end(of: last + 1) - start(of: first) <= maxLength {
            last += 1
            states[last] = .claimed
        }
        return start(of: first) + (filled[first] ?? 0)..<end(of: last)
    }

    /// Records bytes written to disk. Bytes of one claimed range must arrive in order.
    mutating func record(_ range: Range<Int64>) {
        for piece in pieces(in: range) where states[piece] != .done {
            if range.upperBound >= end(of: piece) {
                states[piece] = .done
                filled[piece] = nil
                doneBytes += length(of: piece)
            } else {
                filled[piece] = range.upperBound - start(of: piece)
            }
        }
    }

    /// Adds pieces that someone else has finished.
    mutating func merge(_ bitmap: Data) {
        let other = PieceMap(size: size, bitmap: bitmap)
        for piece in states.indices where other.states[piece] == .done && states[piece] != .done {
            states[piece] = .done
            filled[piece] = nil
            doneBytes += length(of: piece)
        }
    }

    /// Gives back what was claimed but never finished.
    mutating func release(_ range: Range<Int64>) {
        for piece in pieces(in: range) where states[piece] == .claimed { states[piece] = .missing }
    }

    /// Reserves everything in `range` that isn't on disk yet, for someone else to fetch.
    mutating func reserve(_ range: Range<Int64>) {
        for piece in pieces(in: range.clamped(to: 0..<size)) where states[piece] == .missing { states[piece] = .claimed }
    }

    /// Where to cut a range that is being fetched, so a second connection can take the later half.
    func splitPoint(of range: Range<Int64>) -> Int64? {
        let length = range.upperBound - range.lowerBound
        guard length >= 4 * Self.pieceSize else { return nil }
        let middle = range.lowerBound + length / 2
        return (middle / Self.pieceSize + 1) * Self.pieceSize
    }

    /// Forgets finished pieces outside `keep` until at most `limit` bytes are left. Returns what to erase.
    mutating func evict(downTo limit: Int64, keeping keep: [Range<Int64>]) -> [Range<Int64>] {
        guard doneBytes > limit else { return [] }
        var erased: [Range<Int64>] = []
        for piece in states.indices where states[piece] == .done {
            if doneBytes <= limit { break }
            let range = start(of: piece)..<end(of: piece)
            guard !keep.contains(where: { $0.overlaps(range) }) else { continue }
            states[piece] = .missing
            doneBytes -= length(of: piece)
            erased.append(range)
        }
        return erased
    }
}
