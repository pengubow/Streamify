import SwiftUI

// Every feature that needs a newer iOS lives in this file, next to what older phones get instead.

enum GlassTone {
    /// Buttons and menus.
    static let normal = 0.45
    /// The bar at the bottom, which text scrolls under all the time.
    static let bar = 0.62
}

private struct IsCardCover: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Set in the copy of a poster that a closing card turns into.
    var isCardCover: Bool {
        get { self[IsCardCover.self] }
        set { self[IsCardCover.self] = newValue }
    }
}

extension UIHostingController {
    /// For views that move around on screen and must not react to its edges.
    func ignoreSafeArea() {
        if #available(iOS 16.4, *) { safeAreaRegions = [] }
    }
}

private struct GlassBackground<S: InsettableShape>: ViewModifier {
    let shape: S
    let darkness: Double
    let isInteractive: Bool
    @Environment(\.accessibilityReduceTransparency) private var isOpaque
    @Environment(\.isCardCover) private var isCover

    func body(content: Content) -> some View {
        if isCover {
            // Glass flickers when it fades or changes size. For that moment a plain copy looks calmer.
            content
                .background(shape.fill(.black.opacity(darkness)))
                .overlay(shape.strokeBorder(.white.opacity(0.16), lineWidth: 1))
        } else if #available(iOS 26.0, *) {
            content.glassEffect(.regular.tint(.black.opacity(darkness)).interactive(isInteractive), in: shape)
        } else {
            content
                .background {
                    if isOpaque {
                        shape.fill(Color(white: 0.13))
                    } else {
                        shape.fill(.ultraThinMaterial)
                        shape.fill(.black.opacity(darkness * 0.75))
                    }
                }
                .overlay(shape.strokeBorder(.white.opacity(0.16), lineWidth: 1))
        }
    }
}

private struct ScrollTracker: ViewModifier {
    let space: String
    let action: (CGFloat) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top
            } action: { _, offset in
                action(offset)
            }
        } else {
            content.coordinateSpace(name: space).onPreferenceChange(OffsetKey.self) { action($0) }
        }
    }
}

private struct OffsetKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value += nextValue() }
}

extension View {
    /// Dark Liquid Glass on iOS 26, dark blur with a thin edge before that.
    func glass(in shape: some InsettableShape = Capsule(), darkness: Double = GlassTone.normal, isInteractive: Bool = false) -> some View {
        modifier(GlassBackground(shape: shape, darkness: darkness, isInteractive: isInteractive))
    }

    /// Reports how far a ScrollView has moved. Its content needs `scrollMarker` on older phones.
    func onScroll(in space: String, _ action: @escaping (CGFloat) -> Void) -> some View {
        modifier(ScrollTracker(space: space, action: action))
    }

    @ViewBuilder
    func scrollMarker(in space: String) -> some View {
        if #available(iOS 18.0, *) {
            self
        } else {
            background(GeometryReader { proxy in
                Color.clear.preference(key: OffsetKey.self, value: -proxy.frame(in: .named(space)).minY)
            })
        }
    }

    /// Digits roll when the text changes. Before iOS 16 it just fades.
    @ViewBuilder
    func rollsDigits() -> some View {
        if #available(iOS 16.0, *) { contentTransition(.numericText()) } else { self }
    }

    @ViewBuilder
    func hidesKeyboardOnScroll() -> some View {
        if #available(iOS 16.0, *) { scrollDismissesKeyboard(.immediately) } else { self }
    }

    @ViewBuilder
    func sheetStyle(isTall: Bool = true) -> some View {
        if #available(iOS 16.4, *) {
            presentationDetents(isTall ? [.large] : [.medium, .large])
                .presentationDragIndicator(isTall ? .hidden : .visible)
                .presentationCornerRadius(Metrics.cardRadius)
                .presentationBackground(Color(white: 0.055))
        } else if #available(iOS 16.0, *) {
            presentationDetents(isTall ? [.large] : [.medium, .large])
        } else {
            self
        }
    }
}
