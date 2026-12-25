import StreamifyCore
import SwiftUI

struct SettingsScreen: View {
    private enum Page: String, Identifiable {
        case tmdb, debrid, audio, subtitles, genres, log, licences
        var id: String { rawValue }
    }

    @EnvironmentObject private var settings: AppSettings
    @State private var page: Page?

    var body: some View {
        TitledScreen(title: "Settings") {
            Group("Accounts") {
                Row("TMDB key") { page = .tmdb }
                Row("Debrid", value: settings.debrid?.service.name) { page = .debrid }
            }
            Group("Playback") {
                Choice("Quality", selection: $settings.quality, options: [nil, "2160p", "1080p", "720p", "480p"]) { $0 ?? "Best" }
                Row("Audio", value: names(settings.audioLanguages)) { page = .audio }
                Row("Subtitles", value: names(settings.subtitleLanguages)) { page = .subtitles }
            }
            Group("Home") {
                Row("Genres", value: settings.genres.isEmpty ? "Default" : settings.genres.map(\.rawValue).joined(separator: ", ")) { page = .genres }
            }
            Group("Downloads") {
                Choice("Connections", selection: $settings.connections, options: [1, 2, 4, 8, 12, 16]) { String($0) }
            }
            Group("About") {
                Row("Log") { page = .log }
                Row("Licences") { page = .licences }
                HStack {
                    Text("Version")
                    Spacer()
                    Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "").foregroundStyle(Color.dim)
                }
                .rowFrame()
            }
        }
        .sheet(item: $page) { page in
            sheet(page).environmentObject(settings).foregroundStyle(.white).tint(.white).preferredColorScheme(.dark)
        }
    }

    @ViewBuilder
    private func sheet(_ page: Page) -> some View {
        switch page {
        case .tmdb: TMDBForm(button: "Save") { self.page = nil }.sheetStyle(isTall: false)
        case .debrid: DebridForm(button: "Save") { self.page = nil }.sheetStyle()
        case .audio: PickList(title: "Audio", options: Self.languages, selection: $settings.audioLanguages, name: Format.language).sheetStyle()
        case .subtitles: PickList(title: "Subtitles", options: Self.languages, selection: $settings.subtitleLanguages, name: Format.language).sheetStyle()
        case .genres: PickList(title: "Genres", options: Genre.allCases, selection: $settings.genres) { $0.rawValue }.sheetStyle()
        case .log: LogPage().sheetStyle()
        case .licences: LicencePage().sheetStyle()
        }
    }

    private func names(_ codes: [String]) -> String { codes.isEmpty ? "Default" : codes.map(Format.language).joined(separator: ", ") }

    private static let languages = [
        "en", "de", "es", "fr", "it", "pt", "nl", "sv", "no", "da", "fi", "et", "lv", "lt", "pl", "cs", "sk", "hu", "ro", "bg", "el", "tr", "uk", "ru", "hr", "sr", "sl",
        "ar", "he", "fa", "hi", "ta", "te", "bn", "ur", "id", "ms", "th", "vi", "tl", "zh", "ja", "ko"
    ].sorted { Format.language($0) < Format.language($1) }
}

private struct Group<Content: View>: View {
    let name: String
    let content: Content

    init(_ name: String, @ViewBuilder content: () -> Content) {
        self.name = name
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(name).font(.system(size: 15, weight: .semibold)).foregroundStyle(Color.dim).padding(.leading, 16).accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) { content }.background(Color.row, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .padding(.horizontal, Metrics.edge)
        .padding(.bottom, 26)
    }
}

private extension View {
    func rowFrame() -> some View {
        font(.system(size: 17)).padding(.horizontal, 16).frame(minHeight: 54).contentShape(Rectangle())
    }
}

private struct Row: View {
    let name: String
    var value: String?
    let action: () -> Void

    init(_ name: String, value: String? = nil, action: @escaping () -> Void) {
        (self.name, self.value, self.action) = (name, value, action)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(name)
                Spacer(minLength: 20)
                if let value { Text(value).foregroundStyle(Color.dim).lineLimit(1) }
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white.opacity(0.35))
            }
            .rowFrame()
        }
        .buttonStyle(.plain)
    }
}

private struct Choice<Value: Hashable>: View {
    let name: String
    @Binding var selection: Value
    let options: [Value]
    let label: (Value) -> String

    init(_ name: String, selection: Binding<Value>, options: [Value], label: @escaping (Value) -> String) {
        self.name = name
        _selection = selection
        self.options = options
        self.label = label
    }

    var body: some View {
        Menu {
            Picker(name, selection: $selection) { ForEach(options, id: \.self) { Text(label($0)).tag($0) } }
        } label: {
            HStack(spacing: 10) {
                Text(name)
                Spacer(minLength: 20)
                Text(label(selection)).foregroundStyle(Color.dim)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white.opacity(0.35))
            }
            .rowFrame()
        }
        .foregroundStyle(.white)
    }
}

/// Pick any number. The order of picking is kept, so the first language is tried first.
private struct PickList<Value: Hashable>: View {
    let title: String
    let options: [Value]
    @Binding var selection: [Value]
    let name: (Value) -> String

    var body: some View {
        TitledScreen(title: title, bottomRoom: 40) {
            ForEach(options, id: \.self) { option in
                let place = selection.firstIndex(of: option)
                Button {
                    Haptic.tap()
                    if let place { selection.remove(at: place) } else { selection.append(option) }
                } label: {
                    HStack {
                        Text(name(option))
                        Spacer()
                        if let place { Text("\(place + 1)").font(.system(size: 14, weight: .bold)).foregroundColor(.black).frame(width: 26, height: 26).background(.white, in: Circle()) }
                    }
                    .rowFrame()
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(place == nil ? [] : .isSelected)
            }
        }
    }
}

private struct LogPage: View {
    @State private var text = ""
    @State private var isSharing = false

    var body: some View {
        TitledScreen(title: "Log", bottomRoom: 40) {
            Text(text.isEmpty ? "Empty" : text)
                .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, Metrics.edge)
        }
        .overlay(alignment: .topTrailing) {
            CircleButton(icon: "square.and.arrow.up", label: "Share", size: 44) { isSharing = true }.padding(.top, 7).padding(.trailing, Metrics.edge)
        }
        .task { text = await Task.detached { String((try? String(contentsOf: AppLog.url, encoding: .utf8))?.suffix(60_000) ?? "") }.value }
        .sheet(isPresented: $isSharing) { ShareSheet(items: [AppLog.url]) }
    }
}

private struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: items, applicationActivities: nil) }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct LicencePage: View {
    private let parts: [(name: String, licence: String, url: String)] = [
        ("mpv, through MPVKit", "GPL-3.0", "https://github.com/edde746/MPVKit"),
        ("FFmpeg", "GPL-3.0", "https://ffmpeg.org"),
        ("GRDB.swift", "MIT", "https://github.com/groue/GRDB.swift")
    ]

    var body: some View {
        TitledScreen(title: "Licences", bottomRoom: 40) {
            ForEach(parts, id: \.name) { part in
                Link(destination: URL(string: part.url)!) {
                    HStack {
                        Text(part.name)
                        Spacer()
                        Text(part.licence).foregroundStyle(Color.dim)
                    }
                    .rowFrame()
                }
            }
            Text("This product uses the TMDB API but is not endorsed or certified by TMDB.").font(.system(size: 14)).foregroundStyle(Color.dim).padding(16)
        }
    }
}
