import StreamifyCore
import SwiftUI

/// One round button for every state of a download. It fills up as the download goes on.
struct DownloadButton: View {
    let ref: MediaRef
    var stream: StreamOption?
    var hasGlass = false
    @EnvironmentObject private var downloads: DownloadsModel

    var body: some View {
        switch downloads.status(of: ref) {
        case .none:
            Button { downloads.start(ref, stream: stream) } label: {
                face { if downloads.looking.contains(ref.key) { ProgressView().tint(.white) } else { icon("arrow.down.to.line") } }
            }
            .buttonStyle(PressStyle())
            .disabled(downloads.looking.contains(ref.key))
            .accessibilityLabel("Download")
        case .waiting(let download):
            Menu { WaitingActions(download: download) } label: { face { Ring(download: download, live: downloads.live) } }
                .accessibilityLabel("Downloading")
        case .done(let file):
            Menu {
                Button(role: .destructive) { downloads.delete(file) } label: { Label("Delete download", systemImage: "trash") }
            } label: {
                face { icon("checkmark") }
            }
            .accessibilityLabel("Downloaded")
        }
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 18, weight: .semibold))
    }

    @ViewBuilder
    private func face(@ViewBuilder _ content: () -> some View) -> some View {
        let size: CGFloat = hasGlass ? 50 : 44
        let inside = content().foregroundStyle(.white).frame(width: size, height: size).contentShape(Circle())
        if hasGlass { inside.glass(in: Circle()) } else { inside }
    }
}

struct WaitingActions: View {
    let download: Download
    @EnvironmentObject private var downloads: DownloadsModel

    var body: some View {
        if download.state == .running || download.state == .queued {
            Button { downloads.pause(download.id) } label: { Label("Pause", systemImage: "pause") }
        } else {
            Button { downloads.resume(download.id) } label: { Label(download.state == .failed ? "Try again" : "Resume", systemImage: "arrow.clockwise") }
        }
        Button(role: .destructive) { downloads.cancel(download.id) } label: { Label("Cancel download", systemImage: "xmark") }
    }
}

private struct Ring: View {
    let download: Download
    @ObservedObject var live: LiveDownloads

    var body: some View {
        let value = live.activity[download.id].map { Double($0.receivedBytes) / Double(max($0.totalBytes, 1)) } ?? download.fraction
        ZStack {
            Circle().stroke(.white.opacity(0.22), lineWidth: 2.5)
            Circle().trim(from: 0, to: value).stroke(.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round)).rotationEffect(.degrees(-90))
            Image(systemName: symbol).font(.system(size: 11, weight: .bold)).foregroundStyle(download.state == .failed ? Color.progress : .white)
        }
        .frame(width: 32, height: 32)
        .animation(.linear(duration: 0.5), value: value)
    }

    private var symbol: String {
        switch download.state {
        case .running: return "stop.fill"
        case .queued: return "clock"
        case .paused: return "pause.fill"
        case .failed: return "exclamationmark"
        }
    }
}
