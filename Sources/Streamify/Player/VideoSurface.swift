import AVFoundation
import UIKit

/// The view mpv draws into. Uses Apple's own video layer, which handles HDR, Dolby Vision and PiP.
final class VideoSurface: UIView {
    let videoLayer = AVSampleBufferDisplayLayer()
    let cropper: FrameCropper
    var onLayout: (() -> Void)?
    /// Width divided by height, once known.
    var aspect: CGFloat = 0 { didSet { if aspect != oldValue { setNeedsLayout() } } }
    /// In picture in picture, iOS decides about the size of the video layer.
    var isInPiP = false { didSet { if !isInPiP, oldValue { setNeedsLayout() } } }
    /// Cuts off what is outside of the area for the video.
    private let crop = UIView()
    /// As large as the whole video in the normal view. Pinching only scales it, so the video layer itself never changes.
    private let picture = UIView()
    private var isFilling = false
    /// How far the fingers have pulled, while they do.
    private var pinched: CGFloat?

    override init(frame: CGRect) {
        cropper = FrameCropper(videoLayer)
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        videoLayer.backgroundColor = UIColor.black.cgColor
        videoLayer.isOpaque = true
        videoLayer.videoGravity = .resizeAspect
        crop.clipsToBounds = true
        addSubview(crop)
        crop.addSubview(picture)
        picture.layer.addSublayer(videoLayer)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        if !isInPiP { arrange() }
        onLayout?()
    }

    private func arrange() {
        let fit = fit
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.bounds = CGRect(origin: .zero, size: fit.size)
        videoLayer.contentsScale = window?.screen.nativeScale ?? UIScreen.main.nativeScale
        videoLayer.frame = picture.bounds
        // Here the layer has the exact shape of the video. The window of picture in picture is only close to it,
        // and fitting the video into that would leave black lines.
        videoLayer.videoGravity = aspect > 0 ? .resizeAspectFill : .resizeAspect
        CATransaction.commit()
        place(isFilling ? fit.zoom : 1, fit)
    }

    var isReady: Bool { window != nil && bounds.width > bounds.height && bounds.height > 2 }

    // Size

    /// Follows the fingers. Past both ends it still gives way a little.
    func pinch(by scale: CGFloat) {
        let fit = fit, pulled = (isFilling ? fit.zoom : 1) * scale
        pinched = scale
        place(pulled > fit.zoom ? fit.zoom * pow(pulled / fit.zoom, 0.2) : pulled < 1 ? pow(pulled, 0.2) : pulled, fit)
    }

    /// Springs to the full screen or back to the normal view, whichever way the fingers went.
    func endPinch() {
        guard let scale = pinched else { return }
        pinched = nil
        if abs(scale - 1) > 0.08 { isFilling = scale > 1 }
        let fit = fit, options: UIView.AnimationOptions = [.allowUserInteraction, .beginFromCurrentState]
        let isCalm = UIAccessibility.isReduceMotionEnabled
        UIView.animate(withDuration: isCalm ? 0.2 : 0.45, delay: 0, usingSpringWithDamping: isCalm ? 1 : 0.8, initialSpringVelocity: 0, options: options) {
            self.place(self.isFilling ? fit.zoom : 1, fit)
        }
    }

    private typealias Fit = (area: CGRect, size: CGSize, zoom: CGFloat)

    /// The normal view, and how much larger the video has to be to fill the whole screen.
    private var fit: Fit {
        // Reaches a few points into the rounded corners, which looks better than a tight frame.
        let sides = max(safeAreaInsets.left, safeAreaInsets.right), hasNotch = sides >= 20
        let area = hasNotch ? bounds.insetBy(dx: sides - 4, dy: max(0, safeAreaInsets.bottom / 2 - 4)) : bounds
        guard area.width > 0, area.height > 0 else { return (bounds, bounds.size, 1) }
        let shape = area.width / area.height, aspect = aspect > 0 ? aspect : shape
        // Next to a notch, a small loss at the edges looks better than two kinds of black bars.
        let loss = 1 - min(aspect / shape, shape / aspect)
        let size = Self.size(aspect, in: area.size, fills: hasNotch && loss < 0.12)
        return (area, size, max(1, Self.size(aspect, in: bounds.size, fills: true).width / size.width))
    }

    private static func size(_ aspect: CGFloat, in area: CGSize, fills: Bool) -> CGSize {
        (aspect > area.width / area.height) != fills
            ? CGSize(width: area.width, height: area.width / aspect)
            : CGSize(width: area.height * aspect, height: area.height)
    }

    private func place(_ zoom: CGFloat, _ fit: Fit) {
        // The area grows to the edges of the screen together with the video.
        let part = fit.zoom > 1 ? min(max((zoom - 1) / (fit.zoom - 1), 0), 1) : 0
        crop.frame = fit.area.insetBy(dx: (bounds.minX - fit.area.minX) * part, dy: (bounds.minY - fit.area.minY) * part)
        picture.center = CGPoint(x: crop.bounds.midX, y: crop.bounds.midY)
        picture.transform = CGAffineTransform(scaleX: zoom, y: zoom)
    }

    func setHDR(_ isOn: Bool) {
        if #available(iOS 17.0, *) { videoLayer.wantsExtendedDynamicRangeContent = isOn }
    }

    /// iOS drops the picture of a suspended layer. It has to be flushed before it takes new frames.
    var needsFlush: Bool { videoLayer.requiresFlushToResumeDecoding || videoLayer.status == .failed }

    var showsPicture: Bool {
        if needsFlush { return false }
        if #available(iOS 17.4, *) { return videoLayer.isReadyForDisplay }
        return true
    }
}
