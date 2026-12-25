import StreamifyCore
import SwiftUI

/// A text with small boxes behind it. `HDR` and `Dolby Vision` look like this everywhere.
struct BadgeText: View {
    let text: String
    let badges: [String]

    init(_ text: String, _ badges: [String] = []) {
        self.text = text
        self.badges = badges
    }

    init(_ text: String, _ badge: String?) { self.init(text, badge.map { [$0] } ?? []) }
    init(_ version: any VideoVersion) { self.init(version.quality ?? "Unknown quality", version.range) }

    var body: some View {
        HStack(spacing: 6) {
            Text(text)
            ForEach(badges, id: \.self) { badge in
                Text(badge)
                    .font(.system(size: 11, weight: .heavy))
                    .foregroundStyle(.black)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(.white, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .transition(.scale(scale: 0.5).combined(with: .opacity))
            }
        }
    }
}

extension VideoVersion {
    /// The same in one text, for menus and VoiceOver.
    var label: String { [quality ?? "Unknown quality", range].compactMap { $0 }.joined(separator: " ") }
}

/// A line in a list to pick from, with a mark on the one that is on.
struct PickLabel: View {
    let title: BadgeText
    var details = ""
    var mark = "checkmark"
    let isOn: Bool

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                title.font(.system(size: 16, weight: .medium))
                if !details.isEmpty { Text(details).font(.system(size: 13)).foregroundStyle(Color.dim).lineLimit(2) }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            if isOn { Image(systemName: mark).font(.system(size: 14, weight: .semibold)) }
        }
        .foregroundStyle(.white)
        .padding(.vertical, 9)
        .frame(minHeight: 46)
        .contentShape(Rectangle())
    }
}
