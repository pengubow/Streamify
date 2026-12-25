import StreamifyCore
import SwiftUI

/// Asks for a key, tries it, and only saves one that works.
struct TMDBForm: View {
    let button: String
    let onDone: () -> Void
    @EnvironmentObject private var settings: AppSettings
    @State private var key = ""
    @State private var isBusy = false
    @State private var problem: String?

    var body: some View {
        FormPage(title: "TMDB", button: button, canSubmit: !key.isEmpty, isBusy: isBusy, submit: submit) {
            KeyField(prompt: "TMDB API key", text: $key, hasProblem: problem != nil)
            Problem(text: problem)
            KeyLink(url: URL(string: "https://www.themoviedb.org/settings/api")!)
        }
        .onAppear { key = settings.tmdbKey }
        .onChange(of: key) { _ in problem = nil }
    }

    private func submit() {
        isBusy = true
        let candidate = key.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            let result = await TMDBClient(key: { candidate }).check(candidate)
            isBusy = false
            switch result {
            case .works:
                settings.tmdbKey = candidate
                onDone()
            case .rejected: problem = "TMDB did not accept this key."
            case .unknown: problem = "TMDB could not be reached."
            }
        }
    }
}

struct DebridForm: View {
    let button: String
    let onDone: () -> Void
    @EnvironmentObject private var settings: AppSettings
    @State private var service = DebridService.torbox
    @State private var key = ""
    @State private var clientId = ""
    @State private var isBusy = false
    @State private var problem: String?

    var body: some View {
        FormPage(title: "Debrid", button: button, canSubmit: !key.isEmpty && (service != .putio || !clientId.isEmpty), isBusy: isBusy, submit: submit) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 8)], alignment: .leading, spacing: 8) {
                ForEach(DebridService.allCases) { item in
                    Button {
                        Haptic.tap()
                        service = item
                    } label: {
                        Text(item.name).font(.system(size: 15, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
                            .foregroundStyle(service == item ? .black : .white)
                            .padding(.horizontal, 10).frame(maxWidth: .infinity).frame(height: 44)
                            .background(service == item ? .white : .white.opacity(0.1), in: Capsule())
                    }
                    .buttonStyle(PressStyle(hasHaptic: false))
                    .accessibilityAddTraits(service == item ? .isSelected : [])
                }
            }
            .padding(.bottom, 8)
            if service == .putio { KeyField(prompt: "put.io client ID", text: $clientId, hasProblem: problem != nil) }
            KeyField(prompt: service == .putio ? "put.io token" : "\(service.name) API key", text: $key, hasProblem: problem != nil)
            Problem(text: problem)
            KeyLink(url: service.keyPage)
        }
        .onAppear {
            guard let saved = settings.debrid else { return }
            service = saved.service
            show(saved)
        }
        .onChange(of: service) { service in
            key = ""
            clientId = ""
            problem = nil
            if let saved = settings.debrid, saved.service == service { show(saved) }
        }
        .onChange(of: key) { _ in problem = nil }
    }

    private func show(_ account: DebridAccount) {
        let parts = account.key.split(separator: "@", maxSplits: 1).map(String.init)
        if account.service == .putio, parts.count == 2 { (clientId, key) = (parts[0], parts[1]) } else { key = account.key }
    }

    private func submit() {
        isBusy = true
        let secret = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = DebridAccount(service: service, key: service == .putio ? "\(clientId.trimmingCharacters(in: .whitespaces))@\(secret)" : secret)
        Task {
            let result = await StreamFinder.check(account)
            isBusy = false
            switch result {
            case .works:
                settings.debrid = account
                onDone()
            case .rejected: problem = "\(account.service.name) did not accept this key."
            case .unknown: problem = "\(account.service.name) could not be reached."
            }
        }
    }
}

struct FormPage<Content: View>: View {
    let title: String
    let button: String
    let canSubmit: Bool
    let isBusy: Bool
    let submit: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 34, weight: .bold)).padding(.bottom, 8).accessibilityAddTraits(.isHeader)
            content
            Spacer(minLength: 20)
            PillButton(title: isBusy ? "Checking" : button, isSolid: true, height: 54, isBusy: isBusy, action: submit)
                .opacity(canSubmit ? 1 : 0.4)
                .disabled(!canSubmit)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, Metrics.edge)
        .padding(.top, 26)
        .padding(.bottom, 14)
        .background(Color(white: 0.03).ignoresSafeArea())
        .tint(.white)
    }
}

private struct KeyField: View {
    let prompt: String
    @Binding var text: String
    let hasProblem: Bool

    var body: some View {
        TextField("", text: $text, prompt: Text(prompt).foregroundColor(.white.opacity(0.45)))
            .font(.system(size: 17))
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .padding(.horizontal, 16)
            .frame(height: 54)
            .background(.white.opacity(0.09), in: shape)
            .overlay(shape.strokeBorder(Color.progress.opacity(hasProblem ? 1 : 0), lineWidth: 1))
            .animation(.quick, value: hasProblem)
            .accessibilityLabel(prompt)
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 18, style: .continuous) }
}

private struct Problem: View {
    let text: String?

    var body: some View {
        if let text { Text(text).font(.system(size: 15)).foregroundStyle(Color(red: 1, green: 0.45, blue: 0.45)).padding(.leading, 4) }
    }
}

private struct KeyLink: View {
    let url: URL

    var body: some View {
        Link(destination: url) { Text("Get a key").underline().font(.system(size: 15, weight: .semibold)).foregroundColor(.white) }
            .frame(height: 44)
            .padding(.leading, 4)
    }
}

/// Shown until both keys work.
struct SetupScreen: View {
    @EnvironmentObject private var settings: AppSettings
    @State private var isSecond = false

    var body: some View {
        ZStack {
            if isSecond {
                DebridForm(button: "Done") { settings.isSetUp = true }.transition(.move(edge: .trailing))
            } else {
                TMDBForm(button: "Next") { withAnimation(.easeInOut(duration: 0.35)) { isSecond = true } }.transition(.move(edge: .leading))
            }
        }
        .background(Color(white: 0.03).ignoresSafeArea())
    }
}
