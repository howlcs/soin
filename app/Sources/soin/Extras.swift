import Foundation
import Observation

/// Game files of another language, played with the installed one: Korean
/// champion voices (fetched from Riot's servers) and the fonts of the Chinese
/// game (already in the installed game, only switched on).
/// What the game's text is drawn with.
enum FontChoice: String, CaseIterable, Identifiable, Sendable {
    case original, chinese, custom
    var id: String { rawValue }
    var title: String {
        switch self {
        case .original: "Game's own"
        case .chinese: "Chinese client"
        case .custom: "Your font"
        }
    }
}

@MainActor
@Observable
final class Extras {
    nonisolated static let voiceLocale = "ko_KR"
    nonisolated static let fontLocale = "zh_CN"
    /// Riot's release service: the manifest of the macOS game build.
    nonisolated static let releaseURL = URL(string:
        "https://sieve.services.riotcdn.net/api/v1/products/lol/version-sets/EUW1?q[artifact_type_id]=lol-game-client&q[platform]=macos&q[published]=true")!

    var koreanVoices: Bool { didSet { defaults.set(koreanVoices, forKey: "koreanVoices") } }
    var font: FontChoice { didSet { defaults.set(font.rawValue, forKey: "font") } }
    /// Name of the font files chosen for .custom, if any.
    private(set) var customFontName: String?

    /// Share of the voice download done, while it runs.
    private(set) var voiceProgress: Double?
    private(set) var voiceError: String?
    /// The voices on disk match the installed game.
    private(set) var voicesReady = false
    private(set) var voicesSize: Int64 = 0

    @ObservationIgnored private let defaults = UserDefaults.standard

    init() {
        koreanVoices = defaults.bool(forKey: "koreanVoices")
        font = FontChoice(rawValue: defaults.string(forKey: "font") ?? "")
            ?? (defaults.bool(forKey: "chineseFont") ? .chinese : .original)
        customFontName = Extras.customFontFiles().map {
            String($0.regular.deletingPathExtension().lastPathComponent.dropFirst("regular-".count))
        }
    }

    nonisolated static var voicesDir: URL {
        Paths.dataDir.appendingPathComponent("voices", isDirectory: true).appendingPathComponent(voiceLocale, isDirectory: true)
    }

    nonisolated static var fontsRoot: URL { Paths.dataDir.appendingPathComponent("fonts", isDirectory: true) }
    /// The user's own font: regular.<ext> and optionally bold.<ext>.
    nonisolated static var customFontDir: URL { Paths.dataDir.appendingPathComponent("custom-font", isDirectory: true) }

    nonisolated static func customFontFiles() -> (regular: URL, bold: URL?)? {
        let files = (try? FileManager.default.contentsOfDirectory(at: customFontDir, includingPropertiesForKeys: nil)) ?? []
        guard let regular = files.first(where: { $0.lastPathComponent.hasPrefix("regular-") }) else { return nil }
        return (regular, files.first(where: { $0.lastPathComponent.hasPrefix("bold-") }))
    }

    /// Keeps copies of the chosen font files. With two or more, a file named
    /// "bold" (or "700") draws the heavier weights.
    func chooseCustomFont(_ urls: [URL]) throws {
        let fonts = urls.filter { ["ttf", "otf"].contains($0.pathExtension.lowercased()) }
        func isBold(_ url: URL) -> Bool {
            let name = url.lastPathComponent.lowercased()
            return name.contains("bold") || name.contains("700") || name.contains("heavy") || name.contains("black")
        }
        guard let regular = fonts.first(where: { !isBold($0) }) ?? fonts.first else {
            throw CommandError(message: "Choose a .ttf or .otf font file")
        }
        let bold = fonts.first(where: { $0 != regular && isBold($0) })
        // Copied aside first: the font already chosen stays if a copy fails.
        let fm = FileManager.default
        let staging = Paths.dataDir.appendingPathComponent(".custom-font.\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        try fm.copyItem(at: regular, to: staging.appendingPathComponent("regular-" + regular.lastPathComponent))
        if let bold {
            try fm.copyItem(at: bold, to: staging.appendingPathComponent("bold-" + bold.lastPathComponent))
        }
        try? fm.removeItem(at: Extras.customFontDir)
        try fm.moveItem(at: staging, to: Extras.customFontDir)
        customFontName = regular.deletingPathExtension().lastPathComponent
        font = .custom
    }

    /// Written once a download completed for this game build.
    nonisolated private static var voiceStamp: URL { voicesDir.appendingPathComponent("META/soin.game") }

    nonisolated private static func gameVersion(_ gamePath: String) -> String {
        ImportCache.stableHash(ImportCache.gameStamp(gamePath))
    }

    /// The voices depend on the game alone, not on soin's own tools.
    nonisolated private static func gameBuild(_ gamePath: String) -> String {
        ImportCache.stableHash(ImportCache.fingerprint("\(gamePath)/LeagueofLegends.app/Contents/MacOS/LeagueofLegends"))
    }

    func refresh(gamePath: String?) async {
        let result = await Task.detached { () -> (Bool, Int64) in
            let ready = gamePath.map { path in
                (try? String(contentsOf: Extras.voiceStamp, encoding: .utf8)) == Extras.gameBuild(path)
            } ?? false
            return (ready, Paths.size(of: Extras.voicesDir))
        }.value
        voicesReady = result.0
        voicesSize = result.1
    }

    // MARK: Voices

    var isDownloadingVoices: Bool { voiceProgress != nil }

    /// Fetches the voices, or only the files that changed since the last time.
    func downloadVoices(gamePath: String) async {
        guard !isDownloadingVoices else { return }
        voiceError = nil
        voiceProgress = 0
        defer { voiceProgress = nil }
        do {
            let manifest = try await Extras.manifestURL()
            let report: @Sendable (Double) -> Void = { [weak self] done in
                Task { @MainActor in
                    if self?.voiceProgress != nil { self?.voiceProgress = done }
                }
            }
            try await Task.detached {
                try Extras.runVoices(manifest: manifest, gamePath: gamePath, progress: report)
                try Extras.gameBuild(gamePath).write(to: Extras.voiceStamp, atomically: true, encoding: .utf8)
            }.value
        } catch {
            voiceError = error.localizedDescription
        }
        await refresh(gamePath: gamePath)
    }

    func deleteVoices(gamePath: String?) async {
        try? FileManager.default.removeItem(at: Extras.voicesDir)
        await refresh(gamePath: gamePath)
    }

    nonisolated private static func manifestURL() async throws -> String {
        struct Response: Decodable {
            struct Release: Decodable {
                struct Download: Decodable { let url: String }
                let download: Download
            }
            let releases: [Release]
        }
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: releaseURL, timeoutInterval: 30))
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw CommandError(message: "Riot's release service returned HTTP \(http.statusCode)")
        }
        guard let url = try JSONDecoder().decode(Response.self, from: data).releases.first?.download.url,
              url.hasPrefix("https://"), url.hasSuffix(".manifest")
        else { throw CommandError(message: "Riot's servers gave no game release") }
        return url
    }

    nonisolated private static func runVoices(
        manifest: String, gamePath: String, progress: @escaping @Sendable (Double) -> Void
    ) throws {
        let process = Process()
        process.executableURL = Paths.modTools
        process.arguments = ["voices", manifest, voicesDir.path, "--locale:\(voiceLocale)", "--game:\(gamePath)"]
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice

        let lines = LineSplitter { line in
            let parts = line.split(separator: " ")
            guard parts.count == 3, parts[0] == "Progress:",
                  let done = Double(parts[1]), let total = Double(parts[2]), total > 0 else { return }
            progress(done / total)
        }
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { lines.feed(data) }
        }
        let lastError = LastLine()
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { lastError.feed(data) }
        }
        try ChildProcesses.run(process)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let detail = lastError.value
            throw CommandError(message: detail.hasPrefix("error:")
                ? String(detail.dropFirst("error:".count)).trimmingCharacters(in: .whitespaces)
                : "The voice download failed (exit \(process.terminationStatus))")
        }
    }

    // MARK: Mods to apply

    /// The mods for the extras switched on, made first when missing. Runs off
    /// the main thread.
    nonisolated static func mods(voices: Bool, font: FontChoice, gamePath: String) throws -> [ModToApply] {
        var mods: [ModToApply] = []
        if voices {
            guard (try? String(contentsOf: voiceStamp, encoding: .utf8)) == gameBuild(gamePath) else {
                throw CommandError(message: "Korean voices are not downloaded for this game version yet. Download them in Settings.")
            }
            mods.append(ModToApply(path: voicesDir.path, target: 0, prepared: true))
        }
        if font != .original {
            var arguments = ["fonts", fontLocale]
            var name = fontLocale
            if font == .custom {
                guard let files = customFontFiles() else {
                    throw CommandError(message: "Choose your font file in Settings first.")
                }
                arguments = ["fonts", "custom"]
                name = "custom-" + ImportCache.stableHash(
                    ([files.regular] + (files.bold.map { [$0] } ?? [])).map { $0.lastPathComponent + ImportCache.fingerprint($0.path) }.joined())
                arguments.append("--regular:\(files.regular.path)")
                if let bold = files.bold { arguments.append("--bold:\(bold.path)") }
            }
            let version = gameVersion(gamePath)
            let folder = fontsRoot.appendingPathComponent(version).appendingPathComponent(name)
            let fm = FileManager.default
            if !fm.fileExists(atPath: folder.appendingPathComponent("META/info.json").path) {
                for old in (try? fm.contentsOfDirectory(atPath: fontsRoot.path)) ?? [] where old != version {
                    try? fm.removeItem(at: fontsRoot.appendingPathComponent(old))
                }
                try fm.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
                arguments.insert(folder.path, at: 2)
                try runModTools(arguments + ["--game:\(gamePath)"])
            }
            mods.append(ModToApply(path: folder.path, target: 0, prepared: true))
        }
        return mods
    }
}
