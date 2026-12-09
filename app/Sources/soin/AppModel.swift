import AppKit
import Foundation
import Observation
import ServiceManagement

/// The game install, the user's choices, and the pieces the views share.
@MainActor
@Observable
final class AppModel {
    let catalog = Catalog()
    let library = Library()
    let patcher = Patcher()
    let extras = Extras()

    var gamePath: String? { didSet { defaults.set(gamePath, forKey: "gamePath"); checkGame() } }
    var setupComplete: Bool { didSet { defaults.set(setupComplete, forKey: "setupComplete") } }
    /// Champion name -> selected skin name.
    var selection: [String: String] { didSet { defaults.set(selection, forKey: "selection") } }
    /// Champion name -> in-game skin number the selected skin replaces (0 = default skin).
    var targets: [String: Int] { didSet { defaults.set(targets, forKey: "targets") } }
    var enabledCustoms: Set<String> { didSet { defaults.set(Array(enabledCustoms), forKey: "enabledCustoms") } }
    /// Mods (by path) the user picked over another that changes the same files.
    var conflictWinners: Set<String> { didSet { defaults.set(Array(conflictWinners), forKey: "conflictWinners") } }

    var errorMessage: String?
    /// Set when the installed League can't be patched (see GameCheck).
    private(set) var unsupportedGame: String?
    @ObservationIgnored private var checkedGameStamp: String?
    var update: AvailableUpdate?

    @ObservationIgnored private let defaults = UserDefaults.standard

    nonisolated static let defaultGamePath = "/Applications/League of Legends.app/Contents/LoL/Game"

    init() {
        gamePath = defaults.string(forKey: "gamePath")
        setupComplete = defaults.bool(forKey: "setupComplete")
        selection = defaults.dictionary(forKey: "selection") as? [String: String] ?? [:]
        targets = defaults.dictionary(forKey: "targets") as? [String: Int] ?? [:]
        enabledCustoms = Set(defaults.stringArray(forKey: "enabledCustoms") ?? [])
        conflictWinners = Set(defaults.stringArray(forKey: "conflictWinners") ?? [])

        if let path = gamePath, AppModel.resolveGamePath(path) == nil { gamePath = nil }
        if gamePath == nil, let detected = AppModel.resolveGamePath(AppModel.defaultGamePath), setupComplete {
            gamePath = detected
        }
    }

    var needsSetup: Bool { !setupComplete || gamePath == nil }

    func start() {
        catalog.load()
        Task { await library.refresh() }
        Task { await extras.refresh(gamePath: gamePath) }
        // Map looks were removed; drop what they left behind.
        Task.detached {
            UserDefaults.standard.removeObject(forKey: "selectedMap")
            let fm = FileManager.default
            try? fm.removeItem(at: Paths.dataDir.appendingPathComponent("maps", isDirectory: true))
            for name in ["maps_release.json", "maps_previews.json"] {
                try? fm.removeItem(at: Paths.cacheDir.appendingPathComponent(name))
            }
        }
        Task { update = await AvailableUpdate.check() }
        checkGame()
    }

    /// Checks the game again when it changed since the last check: on launch,
    /// when soin comes to the front (League may have updated meanwhile), and
    /// when the game folder changes.
    func checkGame() {
        guard let gamePath else { unsupportedGame = nil; checkedGameStamp = nil; return }
        let known = checkedGameStamp
        Task {
            let result = await Task.detached { () -> (stamp: String, problem: String?)? in
                let stamp = ImportCache.gameStamp(gamePath)
                guard stamp != known else { return nil }
                do { try GameCheck.run(gamePath); return (stamp, nil) } catch { return (stamp, error.localizedDescription) }
            }.value
            guard let result, self.gamePath == gamePath else { return }
            checkedGameStamp = result.stamp
            unsupportedGame = result.problem
        }
    }

    func report(_ error: Error) {
        errorMessage = error.localizedDescription
    }

    // MARK: Game path

    /// Accepts the League app, its Contents/LoL folder or the Game folder.
    nonisolated static func resolveGamePath(_ raw: String) -> String? {
        guard !raw.isEmpty else { return nil }
        for candidate in ["\(raw)/Contents/LoL/Game", raw, "\(raw)/Game"] {
            let url = URL(fileURLWithPath: candidate)
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("LeagueofLegends.app").path) {
                return url.resolvingSymlinksInPath().path
            }
        }
        return nil
    }

    @discardableResult
    func chooseGamePath(_ raw: String) -> Bool {
        guard let resolved = AppModel.resolveGamePath(raw) else { return false }
        gamePath = resolved
        setupComplete = true
        return true
    }

    // MARK: Selection and apply

    var selectedCustoms: [CustomMod] {
        library.customs.filter { enabledCustoms.contains($0.name) }
    }

    var selectedSkinCount: Int {
        selection.filter { champion, skin in library.isDownloaded(champion: champion, skin: skin) }.count
    }

    func toggle(_ skin: DownloadedSkin) {
        guard !patcher.status.isActive else { return }
        if selection[skin.championName] == skin.skinName {
            selection[skin.championName] = nil
        } else {
            selection[skin.championName] = skin.skinName
        }
    }

    func toggleCustom(_ name: String) {
        guard !patcher.status.isActive else { return }
        if enabledCustoms.contains(name) { enabledCustoms.remove(name) } else { enabledCustoms.insert(name) }
    }

    func apply() {
        // The voices download first; Apply comes back once they are in.
        guard let gamePath, !extras.isDownloadingVoices, !patcher.status.isActive else { return }
        var mods: [ModToApply] = []
        for (champion, skinName) in selection.sorted(by: { $0.key < $1.key }) {
            if let skin = library.downloads.first(where: { $0.championName == champion && $0.skinName == skinName }) {
                mods.append(ModToApply(path: skin.zipURL.path, target: targets[champion] ?? 0,
                                       title: "\(skin.skinName) (\(champion))"))
            }
        }
        mods += selectedCustoms.map { ModToApply(path: $0.url.path, target: 0, title: $0.name) }
        // A mod the user chose wins over the others: it goes last and overrides.
        for i in mods.indices { mods[i].wins = conflictWinners.contains(mods[i].path) }
        mods = mods.filter { !$0.wins } + mods.filter(\.wins)
        let (voices, font) = (extras.koreanVoices, extras.font)
        let run = { [patcher] in
            patcher.apply(mods, gamePath: gamePath) {
                try Extras.mods(voices: voices, font: font, gamePath: gamePath)
            }
        }
        guard voices && !extras.voicesReady else { return run() }
        // After a game update only the changed voice files are fetched again.
        Task {
            await extras.downloadVoices(gamePath: gamePath)
            if let error = extras.voiceError { report(CommandError(message: error)) } else { run() }
        }
    }

    /// The user picked which of two conflicting mods wins; apply again.
    func resolveConflict(_ conflict: ModConflict, winner: String) {
        let loser = winner == conflict.first ? conflict.second : conflict.first
        conflictWinners.remove(loser)
        conflictWinners.insert(winner)
        patcher.conflict = nil
        apply()
    }

    func deleteSkins(champion: String, names: [String]) {
        guard !patcher.status.isActive else { return }
        if let selected = selection[champion], names.contains(selected) { selection[champion] = nil }
        Task {
            do { try await library.delete(championName: champion, skinNames: names) } catch { report(error) }
        }
    }

    func download(_ skins: [Skin]) {
        let requests = skins.compactMap { skin -> DownloadRequest? in
            guard !library.isDownloaded(skin), let url = catalog.downloadURL(for: skin) else { return nil }
            return DownloadRequest(url: url, championName: skin.championName, skinName: skin.name)
        }
        Task {
            do { try await library.download(requests) } catch { report(error) }
        }
    }

    func importCustoms(_ urls: [URL]) {
        Task {
            for url in urls where Library.customExtensions.contains(url.pathExtension.lowercased()) {
                do {
                    let name = try await library.importCustom(url)
                    enabledCustoms.insert(name)
                } catch {
                    report(error)
                }
            }
        }
    }

    func removeCustom(_ name: String) {
        enabledCustoms.remove(name)
        Task { await library.removeCustom(name) }
    }

    func clearSkinsAndCustoms() async {
        selection = [:]
        targets = [:]
        enabledCustoms = []
        await library.clearSkinsAndCustoms()
    }

    // MARK: Launch at login

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                report(error)
            }
        }
    }
}

/// A newer release on GitHub, if the repository has one.
struct AvailableUpdate {
    let version: String
    let url: URL

    static let latestURL = URL(string: "https://api.github.com/repos/howlcs/soin/releases/latest")!

    static func check() async -> AvailableUpdate? {
        struct Release: Decodable { let tag_name: String; let html_url: String }
        guard let release: Release = try? await fetchJSON(latestURL),
              let url = URL(string: release.html_url) else { return nil }
        // Tags look like "v0.1.0" or "v0.1.0-85".
        let remote = String(release.tag_name.drop(while: { $0 == "v" }).split(separator: "-").first ?? "")
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        guard remote.compare(current, options: .numeric) == .orderedDescending else { return nil }
        return AvailableUpdate(version: remote, url: url)
    }
}
