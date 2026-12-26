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
    /// The whole video. Zooming only scales it, so the video layer itself never changes.
    private let picture = UIView()
    /// Black bars inside the video, as parts of its width and height.
    private var bars = UIEdgeInsets.zero
    private var isFilling = false
    /// How far the fingers have pulled, while they do.
    private var pinched: CGFloat?

    override init(frame: CGRect) {
        super.init(frame: frame)
        cropper = FrameCropper(videoLayer) { [weak self] bars in DispatchQueue.main.async { self?.found(bars) } }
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
        place(isFilling ? fit.full : fit.normal, fit)
    }

    var isReady: Bool { window != nil && bounds.width > bounds.height && bounds.height > 2 }

    // Size

    private func found(_ new: UIEdgeInsets) {
        bars = new
        if !isInPiP, pinched == nil { settle() }
    }

    /// Follows the fingers. Past both ends it still gives way a little.
    func pinch(by scale: CGFloat) {
        let fit = fit, zoom = (isFilling ? fit.full : fit.normal) * scale
        pinched = scale
        let end = min(max(zoom, fit.normal), fit.full)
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
            self.place(self.isFilling ? fit.full : fit.normal, fit)
        }
    }

    private struct Fit {
        /// Where nothing is hidden by the notch or the round corners.
        let area: CGRect
        /// The whole video inside of the area, with its bars.
        let size: CGSize
        /// The zoom that makes the picture without its bars just fit into the area, and the one that fills the whole screen with it.
        let normal: CGFloat, full: CGFloat
    }

    private var fit: Fit {
        // Reaches a few points into the rounded corners, which looks better than a tight frame.
        let sides = max(safeAreaInsets.left, safeAreaInsets.right)
        let area = sides >= 20 ? bounds.insetBy(dx: sides - 4, dy: max(0, safeAreaInsets.bottom / 2 - 4)) : bounds
        guard area.width > 0, area.height > 0 else { return Fit(area: bounds, size: bounds.size, normal: 1, full: 1) }
        let aspect = aspect > 0 ? aspect : area.width / area.height
        let size = CGSize(width: min(area.width, area.height * aspect), height: min(area.height, area.width / aspect))
        let width = size.width * (1 - bars.left - bars.right), height = size.height * (1 - bars.top - bars.bottom)
        return Fit(
            area: area, size: size,
            normal: min(area.width / width, area.height / height), full: max(bounds.width / width, bounds.height / height)
        )
    }

    private func place(_ zoom: CGFloat, _ fit: Fit) {
        // The area grows to the edges of the screen together with the video.
        let part = fit.full > fit.normal ? min(max((zoom - fit.normal) / (fit.full - fit.normal), 0), 1) : 0
        crop.frame = fit.area.insetBy(dx: (bounds.minX - fit.area.minX) * part, dy: (bounds.minY - fit.area.minY) * part)
        // Bars can be larger on one side, and the picture between them belongs in the middle.
        picture.center = CGPoint(
            x: crop.bounds.midX + (bars.right - bars.left) / 2 * fit.size.width * zoom,
            y: crop.bounds.midY + (bars.bottom - bars.top) / 2 * fit.size.height * zoom
        )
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
