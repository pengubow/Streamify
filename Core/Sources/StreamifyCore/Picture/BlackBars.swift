/// Finds black bars that are stored in the video itself. Many movies are saved as 16:9 with the bars inside the picture.
public struct BlackBars: Sendable {
    /// How much is black on each side, in pixels.
    public struct Edges: Equatable, Sendable {
        public static let none = Edges()
        public var top = 0, bottom = 0, left = 0, right = 0
    }

    /// The brightness of one frame, in memory.
    public struct Frame {
        let start: UnsafeRawPointer
        let width: Int, height: Int, bytesPerRow: Int
        /// 10 bit video uses two bytes for each pixel, and the upper one is enough here.
        let bytesPerPixel: Int

        public init(start: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int, bytesPerPixel: Int) {
            (self.start, self.width, self.height, self.bytesPerRow, self.bytesPerPixel) = (start, width, height, bytesPerRow, bytesPerPixel)
        }

        fileprivate func level(_ x: Int, _ y: Int) -> Int {
            Int(start.load(fromByteOffset: y * bytesPerRow + x * bytesPerPixel + bytesPerPixel - 1, as: UInt8.self))
        }
    }

    /// What can be cut off. One clear frame is enough, otherwise several have to agree. It goes away at once, so no picture gets lost.
    public private(set) var edges = Edges.none
    /// What the last frame looked like: top, bottom, left and right. Nil where it was too dark to tell.
    public var seen: [Int?] { found.map { $0?.bar } }
    private var found = [Found?](repeating: nil, count: 4)
    private var sides = [Side](repeating: Side(), count: 4)

    public init() {}

    private struct Found {
        let bar: Int
        /// The picture begins with a straight line all across. That holds for bars even when the scene is dark, and for nothing else.
        let isSharp: Bool
    }

    /// Call about twice a second, and more often at the beginning.
    public mutating func look(at frame: Frame) {
        let (width, height) = (frame.width, frame.height)
        guard width >= 64, height >= 64 else { return }
        let columns = Self.spread(96, over: width), rows = Self.spread(96, over: height)
        found = [
            Self.measure(height) { line in columns.map { frame.level($0, line) } },
            Self.measure(height) { line in columns.map { frame.level($0, height - 1 - line) } },
            Self.measure(width) { line in rows.map { frame.level(line, $0) } },
            Self.measure(width) { line in rows.map { frame.level(width - 1 - line, $0) } }
        ]
        for index in 0..<4 {
            let length = index < 2 ? height : width
            // Bars nearly always come in pairs. A single one has to prove itself for longer.
            let own = found[index], other = found[index ^ 1]
            let isPair = own.flatMap { own in other.map { abs(own.bar - $0.bar) <= Self.slack(length) } } ?? false
            sides[index].add(own?.bar, isPair: isPair, isClear: isPair && own?.isSharp == true && other?.isSharp == true, length: length)
        }
        edges = Edges(top: sides[0].cut(height), bottom: sides[1].cut(height), left: sides[2].cut(width), right: sides[3].cut(width))
    }

    private static func spread(_ count: Int, over length: Int) -> [Int] { (0..<count).map { ($0 * 2 + 1) * length / (count * 2) } }

    /// Goes from the edge towards the middle until something differs from the plain dark line at the edge.
    private static func measure(_ length: Int, line: (Int) -> [Int]) -> Found? {
        let edge = line(0)
        guard let darkest = edge.min(), let brightest = edge.max(), brightest <= 48, brightest - darkest <= 8 else { return Found(bar: 0, isSharp: false) }
        // Real bars are never larger than a quarter.
        func parts(_ index: Int, by step: Int) -> Int { line(index).filter { $0 > brightest + step || $0 < darkest - step }.count }
        guard let bar = (1..<length / 4).first(where: { parts($0, by: 6) >= 3 }) else { return nil }
        let next = 2 * tolerance(length)
        return Found(bar: bar, isSharp: parts(max(0, bar - next), by: 1) * 10 <= edge.count && parts(bar + next, by: 1) * 20 >= edge.count * 17)
    }

    /// How exactly frames have to agree.
    private static func tolerance(_ length: Int) -> Int { max(2, length / 400) }
    /// Compression makes the lines next to the picture uneven.
    private static func slack(_ length: Int) -> Int { max(4, length / 100) }

    private struct Side {
        private var bar = 0
        private var recent: [Int] = []
        /// How many frames it takes. Movies that change their format would zoom back and forth all the time otherwise.
        private var patience = 8

        mutating func add(_ found: Int?, isPair: Bool, isClear: Bool, length: Int) {
            guard let found else { return }
            let slack = BlackBars.slack(length), tolerance = BlackBars.tolerance(length)
            if bar > 0, found < bar - slack {
                bar = 0
                recent = []
                patience = min(max(60, patience * 2), 1200)
            }
            if isClear, bar == 0, patience == 8 { bar = found }
            recent.append(found)
            if recent.count > max(patience, 60) { recent.removeFirst() }
            let last = recent.suffix(isPair ? patience : max(patience, 60)).sorted()
            guard last.count >= (isPair ? patience : max(patience, 60)) else { return }
            // The edge of a dark scene moves around, the one of a bar doesn't.
            let usual = last[last.count / 2]
            guard usual > 1, usual > bar + slack || bar == 0, last[0] >= usual - slack,
                  last.filter({ abs($0 - usual) <= tolerance }).count * 2 > last.count else { return }
            bar = usual
        }

        /// The first lines of the picture are often a mix of both. Even numbers, because colors are stored for two lines at once.
        func cut(_ length: Int) -> Int { bar == 0 ? 0 : (bar + BlackBars.tolerance(length) + 1) / 2 * 2 }
    }
}
