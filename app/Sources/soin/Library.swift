import Foundation
import Observation

struct DownloadedSkin: Hashable, Identifiable {
    let championName: String
    let skinName: String
    let zipURL: URL
    var id: String { "\(championName)/\(skinName)" }
}

struct CustomMod: Hashable, Identifiable {
    let name: String
    let url: URL
    var id: String { name }
}

struct DownloadRequest: Hashable {
    let url: URL
    let championName: String
    let skinName: String
}

/// Downloaded skins and imported custom mods on disk.
@MainActor
@Observable
final class Library {
    private(set) var downloads: [DownloadedSkin] = [] {
        didSet { downloadedIds = Set(downloads.map(\.id)) }
    }
    /// "Champion/Skin" of every download, for constant-time lookups from views.
    @ObservationIgnored private(set) var downloadedIds: Set<String> = []
    private(set) var customs: [CustomMod] = []
    /// Text for the download bar while downloads run.
    private(set) var downloadLabel: String?
    private(set) var downloadProgress: (done: Int, total: Int)?
    /// "Champion/Skin" of the downloads in flight.
    private(set) var inFlight: Set<String> = []
    /// Skin archives fetched at the same time.
    static let parallelDownloads = 4

    /// Skin archives only ever come from the LeagueSkins repository.
    nonisolated static let skinSource = "https://raw.githubusercontent.com/"
    /// Largest archive accepted; real skins are a few MB to a few hundred MB.
    nonisolated static let maxSkinBytes: Int64 = 1 << 30

    var isDownloading: Bool { downloadLabel != nil }

    func refresh() async {
        let (skins, mods) = await Task.detached { (Library.scanSkins(), Library.scanCustoms()) }.value
        downloads = skins
        customs = mods
    }

    func isDownloaded(_ skin: Skin) -> Bool {
        _ = downloads  // observe changes
        return downloadedIds.contains("\(skin.championName)/\(skin.name)")
    }

    func isDownloaded(champion: String, skin: String) -> Bool {
        _ = downloads
        return downloadedIds.contains("\(champion)/\(skin)")
    }

    // MARK: Downloads

    /// Requests waiting for a free download slot.
    @ObservationIgnored private var queued: [DownloadRequest] = []
    @ObservationIgnored private var queuedTotal = 0
    @ObservationIgnored private var finished = 0
    @ObservationIgnored private var failures: [String] = []

    /// Downloads skins, a few at a time. Asked while others are running, the
    /// new ones join the same run and the bar counts them in.
    func download(_ requests: [DownloadRequest]) async throws {
        let fresh = requests.filter { !inFlight.contains("\($0.championName)/\($0.skinName)") && !queued.contains($0) }
        guard !fresh.isEmpty else { return }
        // Shown as queued at once, so their cards don't offer a download again.
        for request in fresh { inFlight.insert("\(request.championName)/\(request.skinName)") }
        if queuedTotal == 0 { firstName = fresh[0].skinName }
        queued += fresh
        queuedTotal += fresh.count
        updateLabel()
        guard !isRunning else { return }
        isRunning = true
        defer {
            isRunning = false
            downloadLabel = nil
            downloadProgress = nil
            inFlight = []
            queued = []
            queuedTotal = 0
            finished = 0
        }

        await withTaskGroup(of: (DownloadRequest, Error?).self) { @MainActor group in
            var running = 0
            while true {
                while running < Library.parallelDownloads, !queued.isEmpty {
                    let request = queued.removeFirst()
                    running += 1
                    group.addTask {
                        do { try await Library.fetchSkin(request); return (request, nil) } catch { return (request, error) }
                    }
                }
                guard let (request, error) = await group.next() else { break }
                running -= 1
                inFlight.remove("\(request.championName)/\(request.skinName)")
                finished += 1
                if let error { failures.append("\(request.skinName): \(error.localizedDescription)") }
                // Each finished skin shows up as downloaded right away.
                if error == nil { await refresh() }
                updateLabel()
            }
        }
        await refresh()
        let errors = failures
        let total = finished
        failures = []
        if !errors.isEmpty {
            throw CommandError(message: errors.count == 1
                ? errors[0]
                : "\(errors.count) of \(total) downloads failed. \(errors[0])")
        }
    }

    @ObservationIgnored private var isRunning = false

    @ObservationIgnored private var firstName = ""

    private func updateLabel() {
        downloadLabel = queuedTotal == 1 ? "Downloading \(firstName)" : "Downloading \(queuedTotal) skins"
        downloadProgress = queuedTotal > 1 ? (finished, queuedTotal) : nil
    }

    /// Downloads a skin archive and moves it into place only once it is
    /// complete and looks like a zip, so an interrupted download never leaves a
    /// broken skin behind.
    nonisolated static func fetchSkin(_ request: DownloadRequest) async throws {
        guard request.url.absoluteString.hasPrefix(skinSource) else {
            throw CommandError(message: "Refusing to download from \(request.url.host() ?? "unknown host")")
        }
        let skin = try component(request.skinName)
        let dir = Paths.skins.appendingPathComponent(try component(request.championName))
            .appendingPathComponent(skin)
        let destination = dir.appendingPathComponent("\(skin).zip")

        let (temp, response) = try await URLSession.shared.download(from: request.url)
        defer { try? FileManager.default.removeItem(at: temp) }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw CommandError(message: "Download failed (HTTP \(http.statusCode))")
        }
        let size = (try? temp.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 } ?? 0
        guard size > 0 else { throw CommandError(message: "Downloaded file is empty") }
        guard Int64(size) <= maxSkinBytes else { throw CommandError(message: "Downloaded file is too large") }
        let handle = try FileHandle(forReadingFrom: temp)
        let magic = try handle.read(upToCount: 2)
        try handle.close()
        guard magic == Data("PK".utf8) else { throw CommandError(message: "Downloaded file is not a zip archive") }

        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        // Copy next to the destination first, then rename over it: the rename
        // is atomic, a copy across volumes is not.
        let part = dir.appendingPathComponent(".\(skin).zip.part")
        try? fm.removeItem(at: part)
        try fm.copyItem(at: temp, to: part)
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: part, to: destination)
    }

    func delete(championName: String, skinNames: [String]) async throws {
        let champion = Paths.skins.appendingPathComponent(try Library.component(championName))
        for name in skinNames {
            let dir = champion.appendingPathComponent(try Library.component(name))
            if FileManager.default.fileExists(atPath: dir.path) {
                try FileManager.default.removeItem(at: dir)
            }
        }
        if (try? FileManager.default.contentsOfDirectory(atPath: champion.path))?.isEmpty == true {
            try? FileManager.default.removeItem(at: champion)
        }
        await refresh()
    }

    // MARK: Customs

    nonisolated static let customExtensions = ["zip", "fantome", "modpkg"]

    func importCustom(_ source: URL) async throws -> String {
        let name = try await Task.detached { try Library.importCustomFile(source) }.value
        await refresh()
        return name
    }

    nonisolated static func importCustomFile(_ source: URL) throws -> String {
        let ext = source.pathExtension.lowercased()
        guard customExtensions.contains(ext) else {
            throw CommandError(message: "File must be a .zip, .fantome or .modpkg")
        }
        let name = source.deletingPathExtension().lastPathComponent
            .filter { $0.isLetter || $0.isNumber || "-_ .".contains($0) }
            .trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name != ".", name != ".." else { throw CommandError(message: "Invalid mod name") }

        let fm = FileManager.default
        if ext == "modpkg" {
            // Unpacked by mod-tools into a mod folder, which import reads as is.
            let destination = Paths.customs.appendingPathComponent(name, isDirectory: true)
            let temp = Paths.customs.appendingPathComponent(".\(name).\(UUID().uuidString).tmp", isDirectory: true)
            defer { try? fm.removeItem(at: temp) }
            try runModTools(["modpkg", source.path, temp.path, "--name:\(name)"])
            removeCustom(named: name)
            try fm.moveItem(at: temp, to: destination)
        } else {
            let destination = Paths.customs.appendingPathComponent("\(name).\(ext)")
            removeCustom(named: name)
            try fm.copyItem(at: source, to: destination)
        }
        return name
    }

    func removeCustom(_ name: String) async {
        Library.removeCustom(named: name)
        await refresh()
    }

    nonisolated private static func removeCustom(named name: String) {
        for candidate in ["\(name).zip", "\(name).fantome", name] {
            let url = Paths.customs.appendingPathComponent(candidate)
            if FileManager.default.fileExists(atPath: url.path) { try? FileManager.default.removeItem(at: url) }
        }
    }

    // MARK: Storage

    func clearSkinsAndCustoms() async {
        try? FileManager.default.removeItem(at: Paths.skins)
        try? FileManager.default.removeItem(at: Paths.customs)
        await refresh()
    }

    // MARK: Disk scanning

    /// Skin names like "K/DA Kai'Sa" contain '/', which is a path separator.
    /// It is encoded on disk and decoded when read back.
    nonisolated static func component(_ name: String) throws -> String {
        let c = name.replacingOccurrences(of: "/", with: "%2F")
        guard !c.isEmpty, c != ".", c != "..", !c.contains("\0") else {
            throw CommandError(message: "Invalid name: \(name)")
        }
        return c
    }

    nonisolated static func decode(_ component: String) -> String {
        component.replacingOccurrences(of: "%2F", with: "/")
    }

    nonisolated private static func subdirectories(_ url: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
    }

    nonisolated static func scanSkins() -> [DownloadedSkin] {
        var result: [DownloadedSkin] = []
        for champion in subdirectories(Paths.skins) {
            for skin in subdirectories(champion) {
                let zip = skin.appendingPathComponent("\(skin.lastPathComponent).zip")
                if FileManager.default.fileExists(atPath: zip.path) {
                    result.append(DownloadedSkin(championName: decode(champion.lastPathComponent),
                                                 skinName: decode(skin.lastPathComponent), zipURL: zip))
                }
            }
        }
        return result.sorted { ($0.championName, $0.skinName) < ($1.championName, $1.skinName) }
    }

    nonisolated static func scanCustoms() -> [CustomMod] {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: Paths.customs, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? []
        var result: [CustomMod] = []
        for url in entries {
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            if isDir {
                if FileManager.default.fileExists(atPath: url.appendingPathComponent("META/info.json").path) {
                    result.append(CustomMod(name: url.lastPathComponent, url: url))
                }
            } else if ["zip", "fantome"].contains(url.pathExtension.lowercased()) {
                result.append(CustomMod(name: url.deletingPathExtension().lastPathComponent, url: url))
            }
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
