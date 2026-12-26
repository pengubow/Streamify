/// Finds black bars that are stored in the video itself. Many movies are saved as 16:9 with the bars inside the picture.
public struct BlackBars: Sendable {
    /// How much is black on each of the two sides, in pixels.
    public struct Size: Equatable, Sendable {
        public static let none = Size()
        /// Above and below.
        public var vertical = 0
        /// Left and right.
        public var horizontal = 0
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

        fileprivate func isBright(_ x: Int, _ y: Int) -> Bool {
            // Black is 16 in most videos, and compression makes it a little uneven.
            start.load(fromByteOffset: y * bytesPerRow + x * bytesPerPixel + bytesPerPixel - 1, as: UInt8.self) > 22
        }
    }

    /// What can be cut off. It only grows after several frames agree, but shrinks at once, so no picture gets lost.
    public private(set) var size = Size.none
    private var vertical = Side(), horizontal = Side()

    public init() {}

    /// Call about twice a second. The last half minute counts, because some movies change their format in between.
    public mutating func look(at frame: Frame) {
        guard frame.width >= 64, frame.height >= 64 else { return }
        let columns = Self.spread(96, over: frame.width), rows = Self.spread(96, over: frame.height)
        vertical.add(Self.measure(frame.height) { y in columns.lazy.filter { frame.isBright($0, y) }.prefix(3).count == 3 })
        horizontal.add(Self.measure(frame.width) { x in rows.lazy.filter { frame.isBright(x, $0) }.prefix(3).count == 3 })
        size = Size(vertical: vertical.bar(of: frame.height), horizontal: horizontal.bar(of: frame.width))
    }

    private static func spread(_ count: Int, over length: Int) -> [Int] { (0..<count).map { ($0 * 2 + 1) * length / (count * 2) } }

    /// Nil when it's too dark to tell.
    private static func measure(_ length: Int, isPicture: (Int) -> Bool) -> (bar: Int, isEven: Bool)? {
        // Real bars are never larger than a quarter.
        let limit = length / 4
        let first = (0..<limit).first(where: isPicture), last = (0..<limit).first { isPicture(length - 1 - $0) }
        guard let bar = [first, last].compactMap({ $0 }).min() else { return nil }
        return (bar, abs((first ?? limit) - (last ?? limit)) <= tolerance(length))
    }

    private static func tolerance(_ length: Int) -> Int { max(2, length / 400) }

    private struct Side {
        private var recent: [(bar: Int, isEven: Bool)] = []

        mutating func add(_ found: (bar: Int, isEven: Bool)?) {
            guard let found else { return }
            recent.append(found)
            if recent.count > 60 { recent.removeFirst() }
        }

        func bar(of length: Int) -> Int {
            let tolerance = BlackBars.tolerance(length)
            guard let smallest = recent.map(\.bar).min(), smallest > 1 else { return 0 }
            // The edge of a dark scene moves around, and it's rarely the same on both sides.
            guard recent.filter({ $0.isEven && $0.bar <= smallest + tolerance }).count >= 5 else { return 0 }
            // The first lines of the picture are often a mix of both.
            return (smallest + tolerance + 1) / 2 * 2
        }
    }
}
