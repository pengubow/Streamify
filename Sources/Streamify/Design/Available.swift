import SwiftUI

// Every feature that needs a newer iOS lives in this file, next to what older phones get instead.

enum GlassTone {
    /// Buttons and menus.
    static let normal = 0.45
    /// The bar at the bottom, which text scrolls under all the time.
    static let bar = 0.62
}

private struct GlassBackground<S: InsettableShape>: ViewModifier {
    let shape: S
    let darkness: Double
    let isInteractive: Bool
    @Environment(\.accessibilityReduceTransparency) private var isOpaque

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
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

private struct ZoomNamespaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

extension EnvironmentValues {
    var zoomNamespace: Namespace.ID? {
        get { self[ZoomNamespaceKey.self] }
        set { self[ZoomNamespaceKey.self] = newValue }
    }
}

private struct ZoomSource: ViewModifier {
    let id: String
    let radius: CGFloat
    @Environment(\.zoomNamespace) private var namespace

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *), let namespace {
            content.matchedTransitionSource(id: id, in: namespace) { $0.clipShape(.rect(cornerRadius: radius, style: .continuous)) }
        } else {
            content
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

    /// The card grows out of the view marked with the same id. Before iOS 18 it slides up instead.
    func zoomSource(_ id: String, radius: CGFloat = Metrics.posterRadius) -> some View {
        modifier(ZoomSource(id: id, radius: radius))
    }

    @ViewBuilder
    func zoomDestination(_ id: String, in namespace: Namespace.ID) -> some View {
        if #available(iOS 18.0, *) {
            navigationTransition(.zoom(sourceID: id, in: namespace))
        } else {
            self
        }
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
