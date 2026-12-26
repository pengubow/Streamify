import AVFoundation
import UIKit

/// The view mpv draws into. Uses Apple's own video layer, which handles HDR, Dolby Vision and PiP.
final class VideoSurface: UIView {
    let videoLayer = AVSampleBufferDisplayLayer()
    private(set) var cropper: FrameCropper!
    var onLayout: (() -> Void)?
    /// Width divided by height, once known.
    var aspect: CGFloat = 0 { didSet { if aspect != oldValue { setNeedsLayout() } } }
    /// In picture in picture, iOS decides about the size of the video layer.
    var isInPiP = false { didSet { if !isInPiP, oldValue { setNeedsLayout() } } }
    /// Cuts off what is outside of the area for the video.
    private let crop = UIView()
    /// The video without its black bars, as large as in the normal view. Pinching only scales it.
    private let picture = UIView()
    /// How much of the width and height of the video is picture, and not a black bar.
    private var part = CGSize(width: 1, height: 1)
    private var isFilling = false
    /// How far the fingers have pulled, while they do.
    private var pinched: CGFloat?

    override init(frame: CGRect) {
        super.init(frame: frame)
        cropper = FrameCropper(videoLayer) { [weak self] part in DispatchQueue.main.async { self?.found(part) } }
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
        // The layer has the shape of the picture, so filling it leaves out the bars. That way it looks the same with frames
        // that still have them and with ones that don't, and the window of picture in picture gets this shape too.
        videoLayer.videoGravity = aspect > 0 ? .resizeAspectFill : .resizeAspect
        CATransaction.commit()
        place(isFilling ? fit.full : 1, fit)
    }

    var isReady: Bool { window != nil && bounds.width > bounds.height && bounds.height > 2 }

    // Size

    private func found(_ new: CGSize) {
        let old = picture.frame.width / part.width
        part = new
        guard !isInPiP, pinched == nil, old > 0 else { return setNeedsLayout() }
        arrange()
        // Starts at the size it had, and grows from there.
        place(old * part.width / picture.bounds.width, fit)
        settle()
    }

    /// Follows the fingers. Past both ends it still gives way a little.
    func pinch(by scale: CGFloat) {
        let fit = fit, zoom = (isFilling ? fit.full : 1) * scale
        pinched = scale
        let end = min(max(zoom, 1), fit.full)
        place(end * pow(zoom / end, 0.2), fit)
    }

    /// Springs to the full screen or back to the normal view, whichever way the fingers went.
    func endPinch() {
        guard let scale = pinched else { return }
        pinched = nil
        if abs(scale - 1) > 0.08 { isFilling = scale > 1 }
        settle()
    }

    private func settle() {
        let fit = fit, options: UIView.AnimationOptions = [.allowUserInteraction, .beginFromCurrentState]
        let isCalm = UIAccessibility.isReduceMotionEnabled
        UIView.animate(withDuration: isCalm ? 0.2 : 0.45, delay: 0, usingSpringWithDamping: isCalm ? 1 : 0.8, initialSpringVelocity: 0, options: options) {
            self.place(self.isFilling ? fit.full : 1, fit)
        }
    }

    private struct Fit {
        /// Where nothing is hidden by the notch or the round corners.
        let area: CGRect
        /// The picture inside of the area, without its bars.
        let size: CGSize
        /// The zoom that fills the whole screen with it.
        let full: CGFloat
    }

    private var fit: Fit {
        // Reaches a few points into the rounded corners, which looks better than a tight frame.
        let sides = max(safeAreaInsets.left, safeAreaInsets.right)
        let area = sides >= 20 ? bounds.insetBy(dx: sides - 4, dy: max(0, safeAreaInsets.bottom / 2 - 4)) : bounds
        guard area.width > 0, area.height > 0 else { return Fit(area: bounds, size: bounds.size, full: 1) }
        let aspect = aspect > 0 ? aspect * part.width / part.height : area.width / area.height
        let size = CGSize(width: min(area.width, area.height * aspect), height: min(area.height, area.width / aspect))
        return Fit(area: area, size: size, full: max(bounds.width / size.width, bounds.height / size.height))
    }

    private func place(_ zoom: CGFloat, _ fit: Fit) {
        // The area grows to the edges of the screen together with the picture.
        let part = fit.full > 1 ? min(max((zoom - 1) / (fit.full - 1), 0), 1) : 0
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
