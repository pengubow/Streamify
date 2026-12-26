import AVFoundation
import ObjectiveC
import StreamifyCore
import UIKit

/// Looks at the frames on their way from mpv to the video layer, finds black bars that are part of them, and can cut those off.
/// The window of picture in picture gets its shape from the frames, so that is the only way to change it.
final class FrameCropper: @unchecked Sendable {
    private struct Work {
        var bars = BlackBars()
        var width = 0, height = 0
        var looks = 0
        var lastLook = CMTime.invalid
        var isOn = false
        var hasCut = false
        var pool: CVPixelBufferPool?
        var poolSize = (width: 0, height: 0, format: OSType(0))
        var format: CMVideoFormatDescription?
    }

    private typealias Enqueue = @convention(c) (AnyObject, Selector, CMSampleBuffer) -> Void
    nonisolated(unsafe) private static var key: UInt8 = 0
    nonisolated(unsafe) private static var isListening = false
    /// All have brightness and color in two separate parts. The value is the size of one pixel of brightness.
    private static let formats: [OSType: Int] = [
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: 1, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: 1,
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange: 2, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange: 2
    ]

    private let lock = NSLock()
    private var work = Work()
    /// How much of the width and height is picture. Called on mpv's thread.
    private let onPicture: @Sendable (CGSize) -> Void

    init(_ layer: AVSampleBufferDisplayLayer, onPicture: @escaping @Sendable (CGSize) -> Void) {
        self.onPicture = onPicture
        // The same object that mpv gives its frames to.
        let target: NSObject
        if #available(iOS 17.0, *) { target = layer.sampleBufferRenderer } else { target = layer }
        objc_setAssociatedObject(target, &Self.key, self, .OBJC_ASSOCIATION_RETAIN)
        Self.listen(to: target)
    }

    /// Cuts the bars off from the next frame on.
    var isOn: Bool {
        get { lock.withLock { work.isOn } }
        set { lock.withLock { (work.isOn, work.hasCut) = (newValue, work.hasCut && newValue) } }
    }

    /// No frame without bars has come through yet.
    var isWaiting: Bool { lock.withLock { work.isOn && !work.hasCut && work.bars.edges != .none } }

    /// For the log.
    var summary: String {
        lock.withLock {
            let edges = work.bars.edges, seen = work.bars.seen.map { $0.map(String.init) ?? "dark" }.joined(separator: "/")
            return "\(work.width)×\(work.height) video, bars \(edges.top)/\(edges.bottom)/\(edges.left)/\(edges.right), last seen \(seen), \(work.looks) looks"
        }
    }

    private static func listen(to target: NSObject) {
        let name = NSSelectorFromString("enqueueSampleBuffer:")
        guard !isListening, let method = class_getInstanceMethod(object_getClass(target), name) else { return }
        isListening = true
        let original = unsafeBitCast(method_getImplementation(method), to: Enqueue.self)
        let replacement: @convention(block) (AnyObject, CMSampleBuffer) -> Void = { target, sample in
            let cropper = objc_getAssociatedObject(target, &key) as? FrameCropper
            original(target, name, cropper?.pass(sample) ?? sample)
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }

    // Frames, on mpv's thread

    /// Nil when the frame can stay as it is.
    private func pass(_ sample: CMSampleBuffer) -> CMSampleBuffer? {
        guard let pixels = CMSampleBufferGetImageBuffer(sample), let pixelSize = Self.formats[CVPixelBufferGetPixelFormatType(pixels)] else { return nil }
        return lock.withLock {
            look(at: pixels, pixelSize, time: CMSampleBufferGetPresentationTimeStamp(sample))
            let edges = work.bars.edges
            // The layer cuts off bars by itself while they are on two sides and even.
            let isOdd = (edges.top + edges.bottom > 0 && edges.left + edges.right > 0) || abs(edges.top - edges.bottom) > 8 || abs(edges.left - edges.right) > 8
            guard work.isOn || isOdd, edges != .none, let part = cut(pixels, pixelSize, by: edges), let result = copy(of: sample, with: part) else { return nil }
            work.hasCut = true
            return result
        }
    }

    private func look(at pixels: CVPixelBuffer, _ pixelSize: Int, time: CMTime) {
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels), old = work.bars.edges
        if width != work.width || height != work.height {
            (work.width, work.height, work.bars, work.looks) = (width, height, BlackBars(), 0)
        } else if work.lastLook.isValid, work.looks > 24, abs((time - work.lastLook).seconds) < 0.5 {
            return
        }
        guard CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let start = CVPixelBufferGetBaseAddressOfPlane(pixels, 0) else { return }
        work.lastLook = time
        work.looks += 1
        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        work.bars.look(at: BlackBars.Frame(start: start, width: width, height: height, bytesPerRow: bytesPerRow, bytesPerPixel: pixelSize))
        let new = work.bars.edges
        guard new != old else { return }
        AppLog.write("Player: black bars in the \(width)×\(height) video: top \(new.top), bottom \(new.bottom), left \(new.left), right \(new.right)")
        onPicture(CGSize(width: 1 - CGFloat(new.left + new.right) / CGFloat(width), height: 1 - CGFloat(new.top + new.bottom) / CGFloat(height)))
    }

    /// A smaller frame with only the picture. The pixels are copied as they are, so HDR and Dolby Vision stay the same.
    private func cut(_ pixels: CVPixelBuffer, _ pixelSize: Int, by edges: BlackBars.Edges) -> CVPixelBuffer? {
        let size = (width: work.width - edges.left - edges.right, height: work.height - edges.top - edges.bottom, format: CVPixelBufferGetPixelFormatType(pixels))
        if work.pool == nil || work.poolSize != size {
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: size.format, kCVPixelBufferWidthKey: size.width, kCVPixelBufferHeightKey: size.height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any], kCVPixelBufferMetalCompatibilityKey: true
            ]
            (work.pool, work.poolSize) = (nil, size)
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &work.pool)
            AppLog.write("Player: cut to \(size.width)×\(size.height) frames\(work.pool == nil ? ", but there is no memory for them" : "")")
        }
        var result: CVPixelBuffer?
        guard let pool = work.pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &result) == kCVReturnSuccess, let result,
              CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard CVPixelBufferLockBaseAddress(result, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(result, []) }
        // Color has half the lines, and half the pixels with two values each, so its lines are just as long.
        for (plane, lines) in [(0, 1), (1, 2)] {
            guard let from = CVPixelBufferGetBaseAddressOfPlane(pixels, plane), let to = CVPixelBufferGetBaseAddressOfPlane(result, plane) else { return nil }
            let fromRow = CVPixelBufferGetBytesPerRowOfPlane(pixels, plane), toRow = CVPixelBufferGetBytesPerRowOfPlane(result, plane)
            for line in 0..<CVPixelBufferGetHeightOfPlane(result, plane) {
                memcpy(to + line * toRow, from + (line + edges.top / lines) * fromRow + edges.left * pixelSize, size.width * pixelSize)
            }
        }
        CVBufferRemoveAllAttachments(result)
        for mode in [CVAttachmentMode.shouldPropagate, .shouldNotPropagate] {
            if let attachments = CVBufferCopyAttachments(pixels, mode) { CVBufferSetAttachments(result, attachments, mode) }
        }
        CVBufferRemoveAttachment(result, kCVImageBufferCleanApertureKey)
        CVBufferRemoveAttachment(result, kCVImageBufferPreferredCleanApertureKey)
        return result
    }

    private func copy(of sample: CMSampleBuffer, with pixels: CVPixelBuffer) -> CMSampleBuffer? {
        if work.format.map({ !CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: pixels) }) ?? true {
            work.format = nil
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels, formatDescriptionOut: &work.format)
        }
        guard let format = work.format else { return nil }
        var timing = CMSampleTimingInfo(), result: CMSampleBuffer?
        CMSampleBufferGetSampleTimingInfo(sample, at: 0, timingInfoOut: &timing)
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &result)
        return result
    }
}
