import StreamifyCore
import SwiftUI

struct DownloadsScreen: View {
    @EnvironmentObject private var downloads: DownloadsModel
    @EnvironmentObject private var router: Router

    var body: some View {
        TitledScreen(title: "Downloads") {
            if downloads.items.isEmpty, downloads.finished.isEmpty {
                if downloads.hasLoaded { Message(icon: "arrow.down.circle", text: "No downloads").padding(.top, 180) }
            } else {
                StorageBar(used: downloads.finished.reduce(0) { $0 + ($1.file.size ?? 0) } + downloads.items.reduce(0) { $0 + $1.download.receivedBytes })
                    .padding(.horizontal, Metrics.edge)
                    .padding(.bottom, 14)
                ForEach(downloads.items) { WaitingRow(item: $0, live: downloads.live) }
                ForEach(downloads.finished) { FinishedRow(item: $0) }
            }
        }
        .alert(downloads.problem ?? "", isPresented: Binding(get: { downloads.problem != nil && router.card == nil }, set: { if !$0 { downloads.problem = nil } })) {
            Button("OK", role: .cancel) {}
        }
    }
}

private struct StorageBar: View {
    let used: Int64
    @State private var space: (free: Int64, total: Int64)?

    var body: some View {
        VStack(spacing: 8) {
            GeometryReader { proxy in
                let total = Double(max(space?.total ?? 1, 1)), taken = Double((space?.total ?? 0) - (space?.free ?? 0))
                ZStack(alignment: .leading) {
                    Rectangle().fill(.white.opacity(0.14))
                    Rectangle().fill(.white.opacity(0.4)).frame(width: proxy.size.width * min(1, taken / total))
                    Rectangle().fill(.white).frame(width: proxy.size.width * min(1, Double(used) / total))
                }
            }
            .frame(height: 8)
            .clipShape(Capsule())
            HStack {
                Text("\(Format.size(used)) used")
                Spacer()
                if let space { Text("\(Format.size(space.free)) free") }
            }
            .font(.system(size: 14)).foregroundStyle(Color.dim)
        }
        .accessibilityElement(children: .combine)
        .task(id: used / 100_000_000) {
            let values = try? AppServices.contentFolder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
            if let free = values?.volumeAvailableCapacityForImportantUsage, let total = values?.volumeTotalCapacity { space = (free, Int64(total)) }
        }
    }
}

/// The same row for everything on this screen.
private struct Row<Details: View, Actions: View>: View {
    let title: Title
    let episode: Episode?
    let ref: MediaRef
    let canPlay: Bool
    @ViewBuilder let details: Details
    @ViewBuilder let actions: Actions
    @EnvironmentObject private var router: Router

    var body: some View {
        HStack(spacing: 14) {
            Button {
                if canPlay { router.play(title, ref) } else { router.open(title, from: "download/\(ref.key)", at: ref) }
            } label: {
                HStack(spacing: 14) {
                    Color.row
                        .frame(width: 128, height: 72)
                        .overlay { Picture(artwork: DownloadsModel.picture(title, episode), size: .still, length: 128) }
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .zoomSource("download/\(ref.key)", radius: 12)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title.name).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                        if let label = ref.episodeLabel {
                            Text(episode.map { $0.name.isEmpty ? label : "\(label) · \($0.name)" } ?? label).lineLimit(1).foregroundStyle(Color.dim)
                        }
                        details
                    }
                    .font(.system(size: 14))
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PressStyle(scale: 0.98))
            Menu { actions } label: {
                Image(systemName: "ellipsis").font(.system(size: 18, weight: .semibold)).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("More")
        }
        .contextMenu { actions }
        .padding(.leading, Metrics.edge)
        .padding(.trailing, 10)
        .padding(.vertical, 9)
    }
}

private struct WaitingRow: View {
    let item: DownloadItem
    @ObservedObject var live: LiveDownloads

    var body: some View {
        let download = item.download, activity = live.activity[item.id]
        let fraction = activity.map { Double($0.receivedBytes) / Double(max($0.totalBytes, 1)) } ?? download.fraction
        Row(title: item.title, episode: item.episode, ref: download.ref, canPlay: download.state == .running) {
            Text(status(activity, fraction)).lineLimit(1).monospacedDigit().foregroundStyle(download.state == .failed ? Color.progress : .dim)
            ProgressLine(value: fraction, color: .white).padding(.top, 6)
        } actions: {
            WaitingActions(download: download)
        }
    }

    private func status(_ activity: DownloadActivity?, _ fraction: Double) -> String {
        let percent = "\(Int(fraction * 100))%"
        switch item.download.state {
        case .queued: return item.download.error == nil ? "Waiting" : DownloadsModel.text(forError: item.download.error)
        case .paused: return "Paused · \(percent)"
        case .failed: return DownloadsModel.text(forError: item.download.error)
        case .running:
            guard let activity, let left = activity.secondsLeft else { return "Starting · \(percent)" }
            return "\(Format.size(Int64(activity.bytesPerSecond)))/s · \(Format.left(left))"
        }
    }
}

private struct FinishedRow: View {
    let item: FinishedItem
    @EnvironmentObject private var downloads: DownloadsModel

    var body: some View {
        Row(title: item.title, episode: item.episode, ref: item.file.ref, canPlay: true) {
            Text([item.file.name, item.file.size.map(Format.size)].compactMap { $0 }.joined(separator: " · ")).lineLimit(1).foregroundStyle(Color.dim)
        } actions: {
            Button(role: .destructive) { downloads.delete(item.file) } label: { Label("Delete", systemImage: "trash") }
        }
    }
}
