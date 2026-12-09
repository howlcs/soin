import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: Customs

struct CustomsView: View {
    @Environment(AppModel.self) private var model
    @State private var importing = false
    @State private var dropTargeted = false

    var body: some View {
        let active = model.patcher.status.isActive
        let customs = model.library.customs

        VStack(spacing: 0) {
            Button {
                importing = true
            } label: {
                VStack(spacing: 6) {
                    Image(systemName: "square.and.arrow.down").font(.title2)
                    Text(active ? "Stop the patcher to add mods" : "Drop .zip, .fantome or .modpkg mods here")
                        .font(.callout.weight(.medium))
                    if !active { Text("or click to choose files").font(.caption).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 22)
                .glassPanel(cornerRadius: 14, tint: dropTargeted ? Color.accentColor.opacity(0.4) : nil)
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(dropTargeted ? Color.accentColor : Color.secondary.opacity(0.4),
                                      style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(active)
            .padding(16)
            .dropDestination(for: URL.self) { urls, _ in
                guard !active else { return false }
                model.importCustoms(urls)
                return true
            } isTargeted: { dropTargeted = $0 }

            if customs.isEmpty {
                EmptyState(symbol: "shippingbox", title: "No custom mods yet")
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
                        ForEach(customs) { custom in
                            CustomTile(custom: custom, active: active)
                        }
                    }
                    .padding([.horizontal, .bottom], 16)
                }
            }
        }
        .navigationTitle("Customs")
        .navigationSubtitle("\(customs.count) mod\(customs.count == 1 ? "" : "s")" +
                            (model.selectedCustoms.isEmpty ? "" : " · \(model.selectedCustoms.count) active"))
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: ["zip", "fantome", "modpkg"].compactMap { UTType(filenameExtension: $0) },
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { model.importCustoms(urls) }
        }
    }
}

private struct CustomTile: View {
    @Environment(AppModel.self) private var model
    let custom: CustomMod
    let active: Bool

    var body: some View {
        let enabled = model.enabledCustoms.contains(custom.name)
        Button {
            model.toggleCustom(custom.name)
        } label: {
            VStack(spacing: 8) {
                Image(systemName: "doc.zipper")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(enabled ? Color.accentColor : .secondary)
                Text(custom.name).font(.callout).lineLimit(2).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 96)
            .padding(8)
            .glassPanel(cornerRadius: 14, tint: enabled ? Color.accentColor.opacity(0.35) : nil, interactive: true)
            .overlay(alignment: .topTrailing) {
                if enabled {
                    Image(systemName: "checkmark.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.accentColor)
                        .padding(6)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(active)
        .help(custom.name)
        .contextMenu {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([custom.url]) }
            Button("Remove", role: .destructive) { model.removeCustom(custom.name) }.disabled(active)
        }
    }
}

// MARK: Settings

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var launchAtLogin = false
    @State private var sizes: StorageSizes?
    @State private var helperState = Helper.State.missing
    @State private var confirmClear = false

    var body: some View {
        let active = model.patcher.status.isActive
        Form {
            SwiftUI.Section("General") {
                Toggle("Launch at login", isOn: Binding(
                    get: { launchAtLogin },
                    set: { model.launchAtLogin = $0; launchAtLogin = model.launchAtLogin }
                ))
                LabeledContent("Game folder") {
                    HStack {
                        Text(model.gamePath ?? "Not set")
                            .font(.callout.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Button("Change…") { chooseGamePath() }
                    }
                }
            }

            SwiftUI.Section {
                LabeledContent("Skins and custom mods") {
                    HStack {
                        Text(sizes.map { formatBytes($0.content) } ?? "…").monospacedDigit()
                        Button("Clear…") { confirmClear = true }
                            .disabled(active || sizes?.content == 0)
                    }
                }
                if let voices = sizes?.voices, voices > 0 {
                    LabeledContent {
                        HStack {
                            Text(formatBytes(voices)).monospacedDigit()
                            Button("Delete") { deleteVoices() }
                                .disabled(active || model.extras.isDownloadingVoices)
                        }
                    } label: {
                        Text("Korean voices")
                        Text("Downloaded again on the next Apply if still switched on")
                    }
                }
                LabeledContent {
                    HStack {
                        Text(sizes.map { formatBytes($0.work) } ?? "…").monospacedDigit()
                        Button("Clear") { clearWork() }
                            .disabled(active || sizes?.work == 0)
                    }
                } label: {
                    Text("Patcher data")
                    Text("Overlay files, rebuilt on every apply")
                }
                LabeledContent {
                    HStack {
                        Text(sizes.map { formatBytes($0.cache) } ?? "…").monospacedDigit()
                        Button("Clear") { clearCache() }
                            .disabled(sizes?.cache == 0)
                    }
                } label: {
                    Text("Cache")
                    Text("Skin list and pictures, fetched again when needed")
                }
                LabeledContent("Total") {
                    Text(sizes.map { formatBytes($0.total) } ?? "…").monospacedDigit().fontWeight(.medium)
                }
            } header: {
                Text("Storage")
            } footer: {
                if active {
                    Text("Stop the patcher before clearing data.")
                } else {
                    Text("Overlay files share most of their data with the game, so the Finder shows them much bigger than the space they really take.")
                }
            }

            SwiftUI.Section("Game patcher") {
                LabeledContent {
                    HStack {
                        Text(helperText).foregroundStyle(.secondary)
                        if helperState == .ready {
                            Button("Remove") { removeHelper() }.disabled(active)
                        } else {
                            Button("Install") { installHelper() }
                        }
                    }
                } label: {
                    Text("Admin helper")
                    Text("Only the patcher runs as root, to reach the game.")
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
        .task {
            launchAtLogin = model.launchAtLogin
            helperState = Helper.state()
            await refreshSizes()
        }
        .confirmationDialog("Delete all downloaded skins and custom mods?", isPresented: $confirmClear) {
            Button("Delete", role: .destructive) {
                Task { await model.clearSkinsAndCustoms(); await refreshSizes() }
            }
        }
    }

    private var helperText: String {
        switch helperState {
        case .ready: "Installed"
        case .outdated: "Needs update"
        case .missing: "Not installed"
        }
    }

    private func refreshSizes() async {
        sizes = await Task.detached { StorageSizes.measure() }.value
    }

    private func deleteVoices() {
        Task {
            await model.extras.deleteVoices(gamePath: model.gamePath)
            await refreshSizes()
        }
    }

    private func clearCache() {
        Task {
            URLCache.shared.removeAllCachedResponses()
            await Task.detached {
                let fm = FileManager.default
                for name in (try? fm.contentsOfDirectory(atPath: Paths.cacheDir.path)) ?? [] {
                    try? fm.removeItem(at: Paths.cacheDir.appendingPathComponent(name))
                }
            }.value
            await refreshSizes()
        }
    }

    private func clearWork() {
        Task {
            await Task.detached {
                try? FileManager.default.removeItem(at: Paths.installed)
                try? FileManager.default.removeItem(at: Paths.overlay)
                try? FileManager.default.removeItem(at: Paths.config)
            }.value
            await refreshSizes()
        }
    }

    private func installHelper() {
        Task {
            do { try await Task.detached { try Helper.ensureInstalled() }.value } catch { model.report(error) }
            helperState = Helper.state()
        }
    }

    private func removeHelper() {
        Task {
            do { try await Task.detached { try Helper.remove() }.value } catch { model.report(error) }
            helperState = Helper.state()
        }
    }

    private func chooseGamePath() {
        if let path = pickGameFolder(), !model.chooseGamePath(path) {
            model.errorMessage = "That folder doesn't contain League of Legends."
        }
    }
}

// MARK: Setup

struct SetupView: View {
    @Environment(AppModel.self) private var model
    @State private var candidate: String? = AppModel.resolveGamePath(AppModel.defaultGamePath)
    @State private var invalid = false

    var body: some View {
        VStack(spacing: 22) {
            AppLogo(size: 72)
            VStack(spacing: 6) {
                Text("Welcome to soin").font(.title.weight(.semibold))
                Text(candidate != nil ? "League of Legends was found on this Mac." : "Select your League of Legends app to get started.")
                    .foregroundStyle(.secondary)
            }
            if let candidate {
                Label(candidate, systemImage: "checkmark.circle.fill")
                    .font(.callout.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(10)
                    .frame(maxWidth: 460)
                    .glassPanel(cornerRadius: 12)
            }
            if invalid {
                Text("That folder doesn't contain League of Legends.").foregroundStyle(.red)
            }
            VStack(spacing: 8) {
                if let candidate {
                    Button("Continue") { model.chooseGamePath(candidate) }
                        .glassButtonStyle(prominent: true)
                        .controlSize(.large)
                        .keyboardShortcut(.defaultAction)
                }
                Button(candidate == nil ? "Choose League of Legends…" : "Wrong one? Choose another…") {
                    if let path = pickGameFolder() {
                        if let resolved = AppModel.resolveGamePath(path) {
                            candidate = resolved
                            invalid = false
                        } else {
                            invalid = true
                        }
                    }
                }
                .glassButtonStyle()
                .controlSize(.large)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor
func pickGameFolder() -> String? {
    let panel = NSOpenPanel()
    panel.title = "Select League of Legends"
    panel.canChooseFiles = true
    panel.canChooseDirectories = true
    panel.treatsFilePackagesAsDirectories = false
    panel.directoryURL = URL(fileURLWithPath: "/Applications")
    return panel.runModal() == .OK ? panel.url?.path : nil
}

/// What soin keeps on disk, in real bytes (overlay clones count only what
/// they don't share with the game).
struct StorageSizes: Sendable {
    var content: Int64 = 0
    var voices: Int64 = 0
    var work: Int64 = 0
    var cache: Int64 = 0
    var total: Int64 = 0

    nonisolated static func measure() -> StorageSizes {
        var sizes = StorageSizes()
        sizes.content = Paths.size(of: Paths.skins) + Paths.size(of: Paths.customs)
        sizes.voices = Paths.size(of: Extras.voicesDir)
        sizes.work = Paths.size(of: Paths.installed) + Paths.size(of: Paths.overlay)
        sizes.cache = Paths.size(of: Paths.cacheDir)
        // Everything in the data folder (fonts too), not only the rows above.
        sizes.total = Paths.size(of: Paths.dataDir) + sizes.cache
        return sizes
    }
}
