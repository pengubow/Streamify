import AVFoundation
import ObjectiveC
import StreamifyCore

/// Looks at the frames on their way from mpv to the video layer, and can cut off black bars that are part of them.
/// The window of picture in picture gets its shape from the frames, so that is the only way to change it.
final class FrameCropper: @unchecked Sendable {
    private struct Work {
        var bars = BlackBars()
        var frameSize = CGSize.zero
        var lastLook = CMTime.invalid
        var isOn = false
        var format: CMVideoFormatDescription?
    }

    private typealias Enqueue = @convention(c) (AnyObject, Selector, CMSampleBuffer) -> Void
    nonisolated(unsafe) private static var key: UInt8 = 0
    /// On the frame while it is cropped. Holds what was there before, because decoders use the same memory again.
    private static let mark = "StreamifyOldAperture" as CFString
    private static let formats: Set<OSType> = [
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
    ]

    private let lock = NSLock()
    private var work = Work()

    init(_ layer: AVSampleBufferDisplayLayer) {
        // The same object that mpv gives its frames to.
        let target: NSObject
        if #available(iOS 17.0, *) { target = layer.sampleBufferRenderer } else { target = layer }
        objc_setAssociatedObject(target, &Self.key, self, .OBJC_ASSOCIATION_RETAIN)
        Self.listen(to: target)
    }

    /// Cuts the bars off from the next frame on.
    var isOn: Bool {
        get { lock.withLock { work.isOn } }
        set { lock.withLock { work.isOn = newValue } }
    }

    var hasBars: Bool { lock.withLock { work.bars.size != .none } }

    /// For a new video.
    func reset() {
        lock.withLock {
            work.bars = BlackBars()
            work.lastLook = .invalid
        }
    }

    nonisolated(unsafe) private static var isListening = false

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
        guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return nil }
        return lock.withLock {
            look(at: pixels, time: CMSampleBufferGetPresentationTimeStamp(sample))
            let bars = work.isOn ? work.bars.size : BlackBars.Size.none
            guard bars != .none || CVBufferCopyAttachment(pixels, Self.mark, nil) != nil else { return nil }
            crop(pixels, by: bars)
            return copy(of: sample, with: pixels)
        }
    }

    private func look(at pixels: CVPixelBuffer, time: CMTime) {
        let size = CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
        if size != work.frameSize {
            work.frameSize = size
            work.bars = BlackBars()
        } else if work.lastLook.isValid, abs((time - work.lastLook).seconds) < 0.5 {
            return
        }
        work.lastLook = time
        let format = CVPixelBufferGetPixelFormatType(pixels)
        guard Self.formats.contains(format), CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let start = CVPixelBufferGetBaseAddressOfPlane(pixels, 0) else { return }
        let is8Bit = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let old = work.bars.size
        work.bars.look(at: BlackBars.Frame(
            start: start, width: Int(size.width), height: Int(size.height),
            bytesPerRow: CVPixelBufferGetBytesPerRowOfPlane(pixels, 0), bytesPerPixel: is8Bit ? 1 : 2
        ))
        let new = work.bars.size
        if new != old {
            AppLog.write("Player: black bars in the \(Int(size.width))×\(Int(size.height)) video: \(new.vertical) above and below, \(new.horizontal) at the sides")
        }
    }

    /// Tells iOS which part of the frame is the picture. Nothing is copied or drawn again, so HDR stays as it is.
    private func crop(_ pixels: CVPixelBuffer, by bars: BlackBars.Size) {
        let old = CVBufferCopyAttachment(pixels, Self.mark, nil) ?? CVBufferCopyAttachment(pixels, kCVImageBufferCleanApertureKey, nil)
        if bars == .none {
            CVBufferRemoveAttachment(pixels, Self.mark)
            if let old, CFDictionaryGetCount((old as! CFDictionary)) > 0 {
                CVBufferSetAttachment(pixels, kCVImageBufferCleanApertureKey, old, .shouldPropagate)
            } else {
                CVBufferRemoveAttachment(pixels, kCVImageBufferCleanApertureKey)
            }
            return
        }
        CVBufferSetAttachment(pixels, Self.mark, old ?? [:] as CFDictionary, .shouldNotPropagate)
        let part: [CFString: Int] = [
            kCVImageBufferCleanApertureWidthKey: Int(work.frameSize.width) - 2 * bars.horizontal,
            kCVImageBufferCleanApertureHeightKey: Int(work.frameSize.height) - 2 * bars.vertical,
            kCVImageBufferCleanApertureHorizontalOffsetKey: 0, kCVImageBufferCleanApertureVerticalOffsetKey: 0
        ]
        CVBufferSetAttachment(pixels, kCVImageBufferCleanApertureKey, part as CFDictionary, .shouldPropagate)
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
