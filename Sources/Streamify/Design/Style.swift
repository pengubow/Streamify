import SwiftUI
import UIKit

enum Metrics {
    static let edge: CGFloat = 20
    static let gap: CGFloat = 10
    static let posterRadius: CGFloat = 14
    static let cardRadius: CGFloat = 32
    static let posterWidth: CGFloat = 122
    static let barHeight: CGFloat = 58
    /// Room below scrolling content for the bar at the bottom.
    static let bottomRoom: CGFloat = 110
}

extension Animation {
    /// The top bar and search. Eases in and out whatever the finger does.
    static var bar: Animation { isReduced ? .quick : .timingCurve(0.45, 0, 0.2, 1, duration: 0.32) }
    static var stretch: Animation { isReduced ? .quick : .spring(response: 0.42, dampingFraction: 0.86) }
    static let tab = Animation.timingCurve(0.3, 0, 0.1, 1, duration: 0.36)
    static let quick = Animation.easeOut(duration: 0.2)
    private static var isReduced: Bool { UIAccessibility.isReduceMotionEnabled }
}

extension Color {
    static let progress = Color(red: 0.9, green: 0.22, blue: 0.23)
    static let dim = Color.white.opacity(0.62)
    static let row = Color(white: 0.09)
}

enum Haptic {
    @MainActor static func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.7) }
}

/// Shrinks a little while pressed.
struct PressStyle: ButtonStyle {
    var scale = 0.95
    var hasHaptic = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .animation(.easeOut(duration: 0.16), value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { if $0, hasHaptic { Haptic.tap() } }
    }
}

struct PillButton: View {
    let title: String
    var icon: String?
    var isSolid = false
    var height: CGFloat = 46
    var isBusy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if isBusy {
                    ProgressView().tint(isSolid ? .black : .white)
                } else if let icon {
                    Image(systemName: icon).font(.system(size: 17, weight: .semibold))
                }
                Text(title).font(.system(size: 17, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(isSolid ? .black : .white)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .padding(.horizontal, 12)
            .contentShape(Capsule())
            .modifier(PillFill(isSolid: isSolid))
        }
        .buttonStyle(PressStyle())
        .disabled(isBusy)
    }
}

struct PillFill: ViewModifier {
    let isSolid: Bool

    func body(content: Content) -> some View {
        if isSolid { content.background(.white, in: Capsule()) } else { content.glass() }
    }
}

struct CircleButton: View {
    let icon: String
    let label: String
    var size: CGFloat = 46
    var iconSize: CGFloat = 18
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            CircleIcon(icon: icon, size: size, iconSize: iconSize)
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(label)
    }
}

struct CircleIcon: View {
    let icon: String
    var size: CGFloat = 46
    var iconSize: CGFloat = 18

    var body: some View {
        Image(systemName: icon)
            .font(.system(size: iconSize, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .contentShape(Circle())
            .glass(in: Circle())
    }
}

struct ProgressLine: View {
    let value: Double
    var color = Color.progress
    var height: CGFloat = 3

    var body: some View {
        GeometryReader { proxy in
            Capsule().fill(.white.opacity(0.28))
            Capsule().fill(color).frame(width: max(height, proxy.size.width * min(max(value, 0), 1)))
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

/// Two or more choices with a sliding highlight.
struct Segments<Value: Hashable>: View {
    let options: [(value: Value, title: String)]
    @Binding var selection: Value
    @Namespace private var space

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.value) { option in
                Button {
                    Haptic.tap()
                    withAnimation(.stretch) { selection = option.value }
                } label: {
                    Text(option.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(selection == option.value ? .white : .white.opacity(0.65))
                        .frame(maxWidth: .infinity)
                        .frame(height: 42)
                        .background {
                            if selection == option.value {
                                Capsule().fill(.white.opacity(0.18)).matchedGeometryEffect(id: "highlight", in: space)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == option.value ? .isSelected : [])
            }
        }
        .padding(4)
        .background(.white.opacity(0.08), in: Capsule())
    }
}

/// A plain screen with a title that stays put and blurs what scrolls under it.
struct TitledScreen<Content: View>: View {
    let title: String
    var bottomRoom = Metrics.bottomRoom
    /// Lies above the rows and below the title.
    var layer: AnyView?
    var isBarAway = false
    @ViewBuilder let content: Content
    @State private var isScrolled = false
    @State private var space = UUID().uuidString

    var body: some View {
        ScrollView(showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: 0) { content }
                .padding(.top, Metrics.barHeight + 10)
                .padding(.bottom, bottomRoom)
                .scrollMarker(in: space)
        }
        .onScroll(in: space) { offset in
            let isUnder = offset > 4
            if isUnder != isScrolled { withAnimation(.quick) { isScrolled = isUnder } }
        }
        .accessibilityHidden(isBarAway)
        .overlay { layer }
        .overlay(alignment: .top) {
            Text(title)
                .font(.system(size: 28, weight: .bold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: Metrics.barHeight)
                .padding(.horizontal, Metrics.edge)
                .background(BarBlur().opacity(isScrolled ? 1 : 0))
                .accessibilityAddTraits(.isHeader)
                .leavesForCard(.top, isAway: isBarAway)
        }
        .background(Color.black.ignoresSafeArea())
    }
}

extension View {
    /// Slides a bar out over its edge of the screen while a card is open.
    func leavesForCard(_ edge: VerticalEdge, isAway: Bool) -> some View {
        let movesLess = UIAccessibility.isReduceMotionEnabled
        return offset(y: isAway && !movesLess ? (edge == .top ? -140 : 140) : 0)
            .opacity(isAway && movesLess ? 0 : 1)
            .animation(.tab, value: isAway)
            .allowsHitTesting(!isAway)
            .accessibilityHidden(isAway)
    }
}

struct BarBlur: View {
    var tint = Color.black.opacity(0.35)

    var body: some View {
        Rectangle()
            .fill(.ultraThinMaterial)
            .overlay(tint)
            .overlay(alignment: .bottom) { Color.white.opacity(0.08).frame(height: 1) }
            .ignoresSafeArea(edges: .top)
    }
}

/// Blurred gray with a hint of the artwork's colour.
struct GrayBar: View {
    let tint: UIColor?

    var body: some View {
        BarBlur(tint: color.opacity(0.58))
    }

    private var color: Color {
        var red: CGFloat = 0.16, green: CGFloat = 0.16, blue: CGFloat = 0.16, alpha: CGFloat = 1
        tint?.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        func mix(_ value: CGFloat) -> Double { 0.16 + (value - 0.16) * 0.16 }
        return Color(red: mix(red), green: mix(green), blue: mix(blue))
    }
}

/// A screen holds this without observing it, so scrolling only redraws what moves along.
@MainActor
final class ScrollPosition: ObservableObject {
    @Published private(set) var offset: CGFloat = 0

    /// Further down, nothing depends on it any more.
    func move(to new: CGFloat) {
        if abs(offset - new) > 0.5, new < 1200 || offset < 1200 { offset = max(0, new) }
    }
}

/// From 0 to 1, slowly at both ends.
func eased(_ value: CGFloat) -> CGFloat {
    let x = min(max(value, 0), 1)
    return x * x * x * (x * (x * 6 - 15) + 10)
}

struct Message: View {
    let icon: String
    let text: String
    var button: (title: String, action: () -> Void)?

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 34, weight: .medium)).foregroundStyle(Color.dim)
            Text(text).font(.system(size: 17, weight: .medium)).multilineTextAlignment(.center)
            if let button {
                PillButton(title: button.title, isSolid: true, action: button.action).frame(width: 170)
            }
        }
        .foregroundStyle(.white)
        .padding(30)
        .frame(maxWidth: .infinity)
    }
}
