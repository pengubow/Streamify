import Combine
import SwiftUI
import StreamifyCore
import UIKit

/// Picks the colour for the gradient behind Home and the card out of a picture.
/// Looks at a 40 pixel wide copy, takes its strongest colours and brightens the result.
enum ArtworkColor {
    static let fallback = UIColor(red: 0.56, green: 0.58, blue: 0.64, alpha: 1)

    private struct Pixel {
        let red, green, blue, score: CGFloat
    }

    static func pick(from image: UIImage) -> UIColor {
        guard let source = image.cgImage, source.width > 0, source.height > 0 else { return fallback }
        let width = 40
        let height = min(54, max(22, width * source.height / source.width))
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return fallback }
        context.interpolationQuality = .medium
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))

        var strong: [Pixel] = []
        var usable: [Pixel] = []
        for index in stride(from: 0, to: bytes.count, by: 4) where bytes[index + 3] > 89 {
            let red = CGFloat(bytes[index]) / 255, green = CGFloat(bytes[index + 1]) / 255, blue = CGFloat(bytes[index + 2]) / 255
            let high = max(red, green, blue)
            let saturation = high > 0 ? (high - min(red, green, blue)) / high : 0
            let light = luminance(red, green, blue)
            if light > 0.24, light < 0.9 {
                usable.append(Pixel(red: red, green: green, blue: blue, score: max(0.2, saturation + light)))
            }
            guard high > 0.26, light > 0.18, saturation > 0.16 else { continue }
            let tooDark = max(0, 0.38 - light) * 1.4, tooBright = max(0, light - 0.86) * 0.7
            let score = saturation * 1.55 + light * 0.45 + high * 0.25 - tooDark - tooBright
            strong.append(Pixel(red: red, green: green, blue: blue, score: max(score, 0.1)))
        }
        if !strong.isEmpty {
            let count = min(max(4, strong.count / 8), 18, strong.count)
            return average(strong.sorted { $0.score > $1.score }.prefix(count))
        }
        return usable.isEmpty ? fallback : average(usable[...])
    }

    private static func average(_ pixels: ArraySlice<Pixel>) -> UIColor {
        let total = pixels.reduce(0) { $0 + $1.score }
        let red = pixels.reduce(0) { $0 + $1.red * $1.score } / total
        let green = pixels.reduce(0) { $0 + $1.green * $1.score } / total
        let blue = pixels.reduce(0) { $0 + $1.blue * $1.score } / total
        let light = luminance(red, green, blue)
        let lift = light < 0.46 ? min(0.58, (0.52 - light) / 0.52) : 0
        return vivid(UIColor(red: red + (1 - red) * lift, green: green + (1 - green) * lift, blue: blue + (1 - blue) * lift, alpha: 1))
    }

    private static func vivid(_ color: UIColor) -> UIColor {
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        guard color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha) else { return color }
        return UIColor(
            hue: hue, saturation: min(1, saturation * 1.26 + 0.05),
            brightness: min(0.92, max(0.58, brightness * 1.12 + 0.04)), alpha: 1
        )
    }

    private static func luminance(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> CGFloat {
        red * 0.2126 + green * 0.7152 + blue * 0.0722
    }
}

/// The six-step fade from the artwork's colour to black.
struct ArtworkGradient: View {
    let color: UIColor?
    static let height: CGFloat = 980
    private static let steps: [(opacity: Double, place: Double)] = [(0.48, 0), (0.36, 0.3), (0.25, 0.56), (0.14, 0.76), (0.05, 0.91), (0, 1)]

    var body: some View {
        ZStack {
            if let color {
                LinearGradient(
                    stops: Self.steps.map { .init(color: Color(uiColor: color).opacity($0.opacity), location: $0.place) },
                    startPoint: .top, endPoint: .bottom
                )
                .id(color)
                .transition(.opacity)
            }
        }
        .frame(height: Self.height)
        .frame(maxWidth: .infinity)
        .animation(.easeInOut(duration: 0.6), value: color)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Finds and remembers the colour of a picture.
@MainActor
final class ArtworkTint: ObservableObject {
    @Published private(set) var color: UIColor?
    private static var known: [String: UIColor] = [:]
    private var current: String?

    /// Uses the first picture that loads.
    func load(_ artworks: [String?]) async {
        for artwork in artworks.compactMap({ $0 }) {
            if artwork == current { return }
            if let saved = Self.known[artwork] {
                current = artwork
                color = saved
                return
            }
            let image = await ImageStore.shared.image(artwork, size: .poster, length: Poster.length)
            guard !Task.isCancelled else { return }
            guard let image else { continue }
            let picked = await Task.detached(priority: .userInitiated) { ArtworkColor.pick(from: image) }.value
            Self.known[artwork] = picked
            guard !Task.isCancelled else { return }
            current = artwork
            color = picked
            return
        }
    }
}
