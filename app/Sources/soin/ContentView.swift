import SwiftUI

enum Pane: String, CaseIterable, Identifiable {
    case champions = "Champions"
    case mySkins = "My Skins"
    case customs = "Customs"
    case voices = "Voices"
    case fonts = "Fonts"
    case settings = "Settings"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .champions: "person.2"
        case .mySkins: "square.stack"
        case .customs: "shippingbox"
        case .voices: "waveform"
        case .fonts: "textformat"
        case .settings: "gearshape"
        }
    }
}

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var section: Pane? = .champions
    @State private var championPath: [Champion] = []

    var body: some View {
        @Bindable var model = model
        Group {
            if model.needsSetup {
                SetupView()
            } else {
                // The sidebar always stays open: no toggle button, no collapsing.
                NavigationSplitView(columnVisibility: .constant(.all)) {
                    Sidebar(section: $section)
                        .toolbar(removing: .sidebarToggle)
                } detail: {
                    // Pages scroll under the floating glass bar.
                    detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                        .safeAreaInset(edge: .bottom, spacing: 0) { BottomBar() }
                    // macOS shrinks the title bar on pages without toolbar items,
                    // which moves the sidebar. An empty item keeps it one height.
                    .toolbar {
                        if #available(macOS 26, *) {
                            ToolbarItem(placement: .primaryAction) {
                                Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
                            }
                            .sharedBackgroundVisibility(.hidden)
                        } else {
                            ToolbarItem(placement: .primaryAction) {
                                Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
                            }
                        }
                    }
                }
            }
        }
        .alert("soin", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .alert("Two mods change the same game files", isPresented: Binding(
            get: { model.patcher.conflict != nil },
            set: { if !$0 { model.patcher.conflict = nil } }
        ), presenting: model.patcher.conflict) { conflict in
            Button(conflict.firstTitle) { model.resolveConflict(conflict, winner: conflict.first) }
            Button(conflict.secondTitle) { model.resolveConflict(conflict, winner: conflict.second) }
            Button("Cancel", role: .cancel) { model.patcher.conflict = nil }
        } message: { conflict in
            Text("\(conflict.firstTitle) and \(conflict.secondTitle) both change some of the same files. Which one should win? soin remembers your choice.")
        }
                .onChange(of: model.patcher.status) { _, status in
            if case .error(let message) = status { model.errorMessage = message }
        }
    }

    @ViewBuilder private var detail: some View {
        switch section ?? .champions {
        case .champions:
            NavigationStack(path: $championPath) {
                ChampionsView()
                    .navigationDestination(for: Champion.self) { ChampionDetailView(champion: $0) }
            }
        case .mySkins: MySkinsView()
        case .customs: CustomsView()
        case .voices: VoicesView()
        case .fonts: FontsView()
        case .settings: SettingsView()
        }
    }
}

private struct Sidebar: View {
    @Environment(AppModel.self) private var model
    @Binding var section: Pane?

    var body: some View {
        List(selection: $section) {
            ForEach([Pane.champions, .mySkins, .customs, .voices, .fonts]) { item in
                Label(item.rawValue, systemImage: item.symbol).tag(item)
            }
        }
        .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 240)
        .safeAreaInset(edge: .top) {
            HStack(spacing: 8) {
                AppLogo(size: 28)
                Text("soin").font(.title2.weight(.semibold))
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                // Settings sits apart, at the bottom of the sidebar.
                Button {
                    section = .settings
                } label: {
                    Label(Pane.settings.rawValue, systemImage: Pane.settings.symbol)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(section == .settings ? Color.accentColor.opacity(0.25) : .clear,
                                    in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, -8)
                .padding(.bottom, 6)
                if let update = model.update {
                    Link("Version \(update.version) available", destination: update.url)
                        .font(.caption)
                }
                Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
    }
}

/// Patcher status, downloads and the Apply / Stop button.
private struct BottomBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        GlassGroup(spacing: 6) {
            VStack(spacing: 6) {
                if let label = model.library.downloadLabel {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(label).lineLimit(1)
                        Spacer()
                        if let progress = model.library.downloadProgress {
                            Text("\(progress.done)/\(progress.total)")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.callout)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glassPanel(cornerRadius: 18)
                }
                HStack(spacing: 10) {
                    statusIcon
                    Text(statusText)
                        .lineLimit(1)
                        .foregroundStyle(model.patcher.status.isActive ? .primary : .secondary)
                        .layoutPriority(1)
                    if let progress = barProgress {
                        ProgressView(value: progress)
                            .progressViewStyle(.linear)
                            .frame(maxWidth: 260)
                            .animation(.smooth(duration: 0.3), value: progress)
                        Text("\(Int(progress * 100))%")
                            .font(.callout)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 36, alignment: .trailing)
                    }
                    Spacer(minLength: 0)
                    let patcher = model.patcher
                    if patcher.status.isActive {
                        Button("Stop", systemImage: "stop.fill") { patcher.stop() }
                            .glassButtonStyle()
                            .controlSize(.large)
                    } else {
                        if !countText.isEmpty {
                            Text(countText).font(.callout).foregroundStyle(.secondary)
                        }
                        Button("Apply", systemImage: "play.fill") { model.apply() }
                            .glassButtonStyle(prominent: true)
                            .controlSize(.large)
                            .disabled(countText.isEmpty || model.extras.isDownloadingVoices || model.unsupportedGame != nil)
                            .help(model.unsupportedGame ?? "")
                            .keyboardShortcut(.return, modifiers: .command)
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, 8)
                .padding(.vertical, 8)
                .glassPanel(cornerRadius: 26)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }

    /// The Apply build, or the voice download when nothing else runs.
    private var barProgress: Double? {
        switch model.patcher.status {
        case .importing, .buildingOverlay: return model.patcher.progress
        case .idle, .error: return model.extras.voiceProgress
        default: return nil
        }
    }

    private var countText: String {
        let skins = model.selectedSkinCount
        let customs = model.selectedCustoms.count
        return [
            skins > 0 ? "\(skins) skin\(skins == 1 ? "" : "s")" : nil,
            customs > 0 ? "\(customs) custom\(customs == 1 ? "" : "s")" : nil,
            model.extras.koreanVoices ? "Korean voices" : nil,
            model.extras.font == .chinese ? "Chinese font"
                : model.extras.font == .custom ? (model.extras.customFontName ?? "Custom font") : nil,
        ].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder private var statusIcon: some View {
        if model.extras.voiceProgress != nil, !model.patcher.status.isActive {
            ProgressView().controlSize(.small)
        } else if model.unsupportedGame != nil, !model.patcher.status.isActive {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        } else {
            patcherIcon
        }
    }

    @ViewBuilder private var patcherIcon: some View {
        switch model.patcher.status {
        case .importing, .buildingOverlay, .waitingForGame, .scanning:
            ProgressView().controlSize(.small)
        case .foundGame, .patching, .inGame:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .gameExited:
            Image(systemName: "arrow.clockwise.circle").foregroundStyle(.secondary)
        case .error:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
        case .idle:
            Image(systemName: "circle").foregroundStyle(.tertiary)
        }
    }

    private var statusText: String {
        if model.extras.voiceProgress != nil, !model.patcher.status.isActive {
            return "Downloading Korean voices…"
        }
        if model.unsupportedGame != nil, !model.patcher.status.isActive {
            return "This League version isn't supported yet"
        }
        return switch model.patcher.status {
        case .idle: "Ready"
        case .importing: "Importing mods…"
        case .buildingOverlay: "Building overlay…"
        case .waitingForGame: "Waiting for game…"
        case .foundGame: "Game found"
        case .scanning: "Scanning game…"
        case .patching: "Mods applied"
        case .inGame: "In game"
        case .gameExited: "Game ended, ready for the next one"
        case .error(let message): message
        }
    }
}
