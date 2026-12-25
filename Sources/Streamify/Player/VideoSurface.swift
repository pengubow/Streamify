import AVFoundation
import UIKit

/// The view mpv draws into. Uses Apple's own video layer, which handles HDR, Dolby Vision and PiP.
final class VideoSurface: UIView {
    let videoLayer = AVSampleBufferDisplayLayer()
    var onLayout: (() -> Void)?
    /// Width divided by height, once known.
    var aspect: CGFloat = 0 { didSet { if aspect != oldValue { setNeedsLayout() } } }
    /// Set by pinching. Nil decides by itself.
    var fillsScreen: Bool? { didSet { UIView.animate(withDuration: 0.25) { self.applyFit() } } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        videoLayer.backgroundColor = UIColor.black.cgColor
        videoLayer.isOpaque = true
        videoLayer.videoGravity = .resizeAspect
        layer.addSublayer(videoLayer)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        applyFit()
        onLayout?()
    }

    var isReady: Bool { window != nil && bounds.width > bounds.height && bounds.height > 2 }

    private func applyFit() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.contentsScale = window?.screen.nativeScale ?? UIScreen.main.nativeScale
        // Reaches a few points into the rounded corners, which looks better than a tight frame.
        let sides = max(safeAreaInsets.left, safeAreaInsets.right)
        let hasNotch = sides >= 20
        let area = hasNotch && fillsScreen != true
            ? bounds.insetBy(dx: sides - 4, dy: max(0, safeAreaInsets.bottom / 2 - 4))
            : bounds
        videoLayer.frame = area
        videoLayer.videoGravity = fillsScreen ?? (hasNotch && loss(in: area) < 0.12) ? .resizeAspectFill : .resizeAspect
        CATransaction.commit()
    }

    /// How much of the picture would be cut off when filling `area`.
    private func loss(in area: CGRect) -> CGFloat {
        guard aspect > 0, area.height > 0 else { return 1 }
        let ratio = aspect / (area.width / area.height)
        return 1 - min(ratio, 1 / ratio)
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
