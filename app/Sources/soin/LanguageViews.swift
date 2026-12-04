import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Champion and announcer voices in another language; the text stays as is.
struct VoicesView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var extras = model.extras
        let active = model.patcher.status.isActive
        Form {
            SwiftUI.Section {
                Toggle(isOn: $extras.koreanVoices) {
                    Text("Korean voices")
                    Text(voiceDetail)
                }
                .disabled(active)
                .onChange(of: extras.koreanVoices) { _, on in
                    if on && !extras.voicesReady, let path = model.gamePath {
                        Task { await extras.downloadVoices(gamePath: path) }
                    }
                }
                if let progress = extras.voiceProgress {
                    ProgressView(value: progress) {
                        Text("Downloading Korean voices… \(Int(progress * 100))%").font(.callout)
                    }
                } else if extras.voicesSize > 0 {
                    LabeledContent("Voice files") {
                        HStack {
                            Text(formatBytes(extras.voicesSize)).monospacedDigit()
                            if !extras.voicesReady {
                                Button("Download") {
                                    if let path = model.gamePath { Task { await extras.downloadVoices(gamePath: path) } }
                                }
                                .disabled(model.gamePath == nil)
                            }
                            Button("Delete") {
                                extras.koreanVoices = false
                                Task { await extras.deleteVoices(gamePath: model.gamePath) }
                            }
                            .disabled(active)
                        }
                    }
                }
            } footer: {
                if let error = extras.voiceError {
                    Text(error).foregroundStyle(.red)
                } else {
                    Text("Champions and the announcer speak Korean; the game's text stays in its language. A skin with its own voice keeps it. Takes effect on the next Apply.")
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Voices")
        .navigationSubtitle(extras.koreanVoices ? "Korean" : "Game's own")
    }

    private var voiceDetail: String {
        let extras = model.extras
        if extras.voicesReady { return "Downloaded, ready to apply." }
        if extras.voicesSize > 0 { return "Download unfinished, or a game update changed some voices." }
        return "Downloads about 3.5 GB from Riot."
    }
}

/// The font the game's Latin text is drawn with.
struct FontsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var extras = model.extras
        let active = model.patcher.status.isActive
        Form {
            SwiftUI.Section {
                Picker("Font", selection: $extras.font) {
                    ForEach(FontChoice.allCases) { choice in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(choice.title)
                            Text(detail(choice)).font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(choice)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                .disabled(active)
            } footer: {
                Text("Replaces the game's Latin fonts everywhere: titles, tooltips, chat and damage numbers. Takes effect on the next Apply.")
            }

            if extras.font == .custom {
                SwiftUI.Section("Your font") {
                    LabeledContent("File") {
                        HStack {
                            Text(extras.customFontName ?? "None chosen").foregroundStyle(.secondary)
                            Button("Choose…") { chooseFont() }.disabled(active)
                        }
                    }
                    if let preview = previewFont {
                        Text("The quick brown fox jumps over the lazy dog. 1234567890")
                            .font(preview)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Fonts")
        .navigationSubtitle(extras.font == .custom ? (extras.customFontName ?? "Your font") : extras.font.title)
    }

    private func detail(_ choice: FontChoice) -> String {
        switch choice {
        case .original: "Beaufort and Spiegel, as Riot ships them."
        case .chinese: "FZDHTK, the font the Chinese client uses."
        case .custom: "Any .ttf or .otf file, for example from fonts.google.com."
        }
    }

    /// The chosen file drawn as is, loaded without installing it.
    private var previewFont: Font? {
        guard let url = Extras.customFontFiles()?.regular,
              let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              let first = descriptors.first
        else { return nil }
        return Font(CTFontCreateWithFontDescriptor(first, 18, nil))
    }

    /// One .ttf/.otf file, or a regular and a bold one together.
    private func chooseFont() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.font]
        panel.allowsMultipleSelection = true
        panel.message = "Choose a font file, or its regular and bold files together"
        guard panel.runModal() == .OK else { return }
        do { try model.extras.chooseCustomFont(panel.urls) } catch { model.report(error) }
    }
}
