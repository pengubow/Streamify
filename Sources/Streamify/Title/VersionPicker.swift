import StreamifyCore
import SwiftUI

struct VersionRequest: Identifiable {
    let ref: MediaRef
    let name: String
    var current: StreamOption?
    let onPick: (StreamOption) -> Void

    var id: String { ref.key }
}

/// Looks up every version of a movie or episode and lets one be picked.
struct VersionPicker: View {
    let request: VersionRequest
    @EnvironmentObject private var services: AppServices
    @Environment(\.dismiss) private var dismiss
    @State private var options: [StreamOption] = []
    @State private var problem: String?

    var body: some View {
        TitledScreen(title: request.name, bottomRoom: 40) {
            if let problem {
                Message(icon: "magnifyingglass", text: problem, button: ("Try again", { Task { await load() } })).padding(.top, 40)
            } else if options.isEmpty {
                ProgressView().tint(.white).frame(maxWidth: .infinity).padding(.top, 80)
            } else {
                VersionGroups(options: options, ref: request.ref, current: request.current?.url, inset: Metrics.edge, isRangeLast: true) { option in
                    request.onPick(option)
                    dismiss()
                }
            }
        }
        .task { await load() }
    }

    private func load() async {
        problem = nil
        do {
            let found = try await services.streams.options(for: request.ref)
            withAnimation(.quick) { options = found }
        } catch {
            if !Task.isCancelled { problem = PlayerSession.text(for: error) }
        }
    }
}

/// Versions under one heading for each quality, which opens and closes.
struct VersionGroups: View {
    let options: [StreamOption]
    let ref: MediaRef
    let current: String?
    let inset: CGFloat
    /// Puts HDR or Dolby Vision at the end of the line, and not after the size.
    var isRangeLast = false
    let onPick: (StreamOption) -> Void
    @State private var open: Set<String>?

    var body: some View {
        let groups = StreamOption.groups(options).map { (name: $0.quality ?? "Other", options: $0.options) }
        let start = groups.first { $0.options.contains { $0.url == current } } ?? groups.first
        let opened = open ?? Set([start?.name].compactMap { $0 })
        ForEach(groups, id: \.name) { group in
            let isOpen = opened.contains(group.name)
            Button {
                Haptic.tap()
                withAnimation(.easeInOut(duration: 0.25)) { open = isOpen ? opened.subtracting([group.name]) : opened.union([group.name]) }
            } label: {
                HStack(spacing: 10) {
                    Text(group.name).font(.system(size: 18, weight: .bold))
                    Spacer()
                    Text("\(group.options.count)").font(.system(size: 15)).monospacedDigit().foregroundStyle(Color.dim)
                    Image(systemName: "chevron.down").font(.system(size: 13, weight: .bold)).rotationEffect(.degrees(isOpen ? 180 : 0))
                }
                .padding(.horizontal, inset)
                .frame(minHeight: 50)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isOpen ? "Open" : "Closed")
            if isOpen {
                ForEach(group.options) { option in row(option).transition(.opacity) }
            }
        }
    }

    private func row(_ option: StreamOption) -> some View {
        HStack(spacing: 4) {
            Button {
                Haptic.tap()
                onPick(option)
            } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(option.details(isRangeLast: isRangeLast)).font(.system(size: 16, weight: option.url == current ? .bold : .medium))
                        Text(option.releaseName).font(.system(size: 13)).foregroundStyle(Color.dim).lineLimit(2)
                    }
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Not a check mark, because that means downloaded here.
                    if option.url == current { Image(systemName: "play.fill").font(.system(size: 13)) }
                }
                .padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(option.url == current ? .isSelected : [])
            VersionDownloadButton(option: option, ref: ref)
        }
        .padding(.leading, inset)
        // The icon lines up with the arrow of the heading.
        .padding(.trailing, max(0, inset - 13))
    }
}

extension StreamOption {
    /// Like `2160p Dolby Vision · 18.4 GB`.
    var label: String { [Format.version(quality, range), size.map(Format.size)].compactMap { $0 }.joined(separator: " · ") }

    /// The same without the quality, for a list that is already sorted by it.
    func details(isRangeLast: Bool) -> String {
        // English is only a guess when nothing is mentioned, so it isn't shown alone.
        let spoken = languages == ["en"] ? nil : languages.prefix(3).map(Format.language).joined(separator: ", ")
        var parts = [size.map(Format.size) ?? "Unknown size", spoken, isReady ? nil : "Not cached"]
        parts.insert(range, at: isRangeLast ? parts.count : 1)
        return parts.compactMap { $0 }.joined(separator: " · ")
    }
}

extension Download {
    var label: String { Format.version(stream.quality, range) }
}

extension MediaFile {
    var label: String { Format.version(quality, range) }
}
