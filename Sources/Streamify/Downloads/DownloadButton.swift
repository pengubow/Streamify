import StreamifyCore
import SwiftUI

/// One round button for the downloads of a movie or episode. It fills up as they go on.
struct DownloadButton: View {
    let ref: MediaRef
    /// Shown above the list of versions.
    let name: String
    var hasGlass = false
    let start: () -> Void
    @EnvironmentObject private var downloads: DownloadsModel
    @EnvironmentObject private var router: Router

    var body: some View {
        let versions = downloads.versions(of: ref), isLooking = downloads.looking.contains(ref.key)
        if versions.isEmpty {
            Button(action: start) {
                face { if isLooking { ProgressView().tint(.white) } else { DownloadIcon(name: "arrow.down.to.line") } }
            }
            .buttonStyle(PressStyle())
            .disabled(isLooking)
            .accessibilityLabel("Download")
        } else {
            Menu {
                ForEach(versions) { version in
                    Section(version.label) { VersionActions(version: version) }
                }
                Section {
                    Button { router.download(ref, name: name) } label: { Label("Download another version", systemImage: "plus") }
                }
            } label: {
                face { VersionState(versions: versions) }
            }
            .accessibilityLabel("Downloads")
        }
    }

    @ViewBuilder
    private func face(@ViewBuilder _ content: () -> some View) -> some View {
        let size: CGFloat = hasGlass ? 50 : 44
        let inside = content().foregroundStyle(.white).frame(width: size, height: size).contentShape(Circle())
        if hasGlass { inside.glass(in: Circle()) } else { inside }
    }
}

/// The same for a single version in a list of them.
struct VersionDownloadButton: View {
    let option: StreamOption
    let ref: MediaRef
    @EnvironmentObject private var downloads: DownloadsModel

    var body: some View {
        if let version = downloads.version(option, of: ref) {
            Menu { VersionActions(version: version) } label: { face { VersionState(versions: [version]) } }
                .accessibilityLabel("Download of this version")
        } else {
            Button { downloads.start(ref, stream: option) } label: { face { DownloadIcon(name: "arrow.down.to.line") } }
                .buttonStyle(PressStyle())
                .accessibilityLabel("Download this version")
        }
    }

    private func face(@ViewBuilder _ content: () -> some View) -> some View {
        content().foregroundStyle(.white).frame(width: 44, height: 44).contentShape(Circle())
    }
}

private struct DownloadIcon: View {
    let name: String
    var body: some View { Image(systemName: name).font(.system(size: 18, weight: .semibold)) }
}

/// A ring while something is still missing, and then a check mark.
private struct VersionState: View {
    let versions: [DownloadsModel.Version]
    @EnvironmentObject private var downloads: DownloadsModel

    var body: some View {
        let waiting = versions.compactMap { version -> Download? in if case .waiting(let download) = version { return download } else { return nil } }
        if let download = waiting.first(where: { $0.state == .running }) ?? waiting.first {
            Ring(download: download, live: downloads.live)
        } else {
            DownloadIcon(name: "checkmark")
        }
    }
}

struct VersionActions: View {
    let version: DownloadsModel.Version
    @EnvironmentObject private var downloads: DownloadsModel

    var body: some View {
        switch version {
        case .waiting(let download): WaitingActions(download: download)
        case .done(let file): Button(role: .destructive) { downloads.delete(file) } label: { Label("Delete download", systemImage: "trash") }
        }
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
