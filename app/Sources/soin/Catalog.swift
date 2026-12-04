import Foundation
import Observation

struct Champion: Codable, Hashable, Identifiable {
    let id: String     // "Aatrox", used in Data Dragon image URLs
    let key: Int       // 266, matches the LeagueSkins ids
    let name: String
    let title: String
}

struct Skin: Hashable, Identifiable {
    let id: Int        // 266007, from skin_ids.json; keys the LeagueSkins lookup
    let name: String   // display name and local download folder name
    let championId: String
    let championName: String  // local download folder name
    var num: Int { id % 1000 }
}

struct Chroma: Hashable, Identifiable {
    let skin: Skin
    let parentName: String
    let colors: [String]
    var id: Int { skin.id }
}

struct SkinGroup: Hashable, Identifiable {
    let base: Skin
    var chromas: [Chroma]
    var id: Int { base.id }
}

struct ChromaInfo: Codable, Hashable {
    let colors: [String]
    let parentId: Int
}

/// Champion and skin data from Data Dragon, LeagueSkins and Community Dragon,
/// cached on disk for a day and served stale when the network is down.
@MainActor
@Observable
final class Catalog {
    private(set) var champions: [Champion] = []
    private(set) var loadingChampions = true
    private(set) var championsError: String?
    private(set) var skinsReady = false
    private(set) var skinsError: String?
    private(set) var chromasReady = false
    private(set) var ddragonVersion = "16.12.1"

    @ObservationIgnored private var skinIds: [Int: String] = [:]
    @ObservationIgnored private var repoPaths: [Int: String] = [:]
    @ObservationIgnored private var chromas: [Int: ChromaInfo] = [:]
    @ObservationIgnored private var nameToId: [String: Int] = [:]
    @ObservationIgnored private var champNameToId: [String: Int] = [:]
    /// Champion key -> its skin ids, so a champion's skins are not found by
    /// scanning every skin of the game.
    @ObservationIgnored private var idsByChampion: [Int: [Int]] = [:]
    /// Champion key -> grouped skins, computed once per catalog load. Views ask
    /// for these on every redraw.
    @ObservationIgnored private var groupCache: [Int: [SkinGroup]] = [:]
    @ObservationIgnored private var championsByName: [String: Champion] = [:]
    @ObservationIgnored private var started = false

    static let skinIdsURL = URL(string: "https://raw.githubusercontent.com/Alban1911/LeagueSkins/main/resources/en/skin_ids.json")!
    static let treeURL = URL(string: "https://api.github.com/repos/Alban1911/LeagueSkins/git/trees/main?recursive=1")!
    static let chromasURL = URL(string: "https://raw.communitydragon.org/latest/plugins/rcp-be-lol-game-data/global/default/v1/skins.json")!
    static let versionsURL = URL(string: "https://ddragon.leagueoflegends.com/api/versions.json")!

    func load() {
        guard !started else { return }
        started = true
        Task { await loadChampions() }
        Task { await loadSkins() }
        Task { await loadChromas() }
    }

    /// Loads again what failed, for example after the network came back.
    func retry() {
        if championsError != nil {
            championsError = nil
            loadingChampions = true
            Task { await loadChampions() }
        }
        if skinsError != nil {
            skinsError = nil
            Task { await loadSkins() }
        }
        if !chromasReady || chromas.isEmpty {
            Task { await loadChromas() }
        }
    }

    // MARK: Loading

    private func loadChampions() async {
        do {
            let version: String = try await DiskCache.value("ddragon_version") {
                let versions: [String] = try await fetchJSON(Catalog.versionsURL)
                guard let first = versions.first else { throw CommandError(message: "No game version") }
                return first
            }
            ddragonVersion = version
            let list: [Champion] = try await DiskCache.value("champions_\(version)") {
                let url = URL(string: "https://ddragon.leagueoflegends.com/cdn/\(version)/data/en_US/champion.json")!
                let file: ChampionFile = try await fetchJSON(url)
                return file.data.values
                    // Skip Riot's "Classic"/Jade duplicates: they mirror real
                    // champions but have no skins in the repo.
                    .compactMap { c in Int(c.key).map { Champion(id: c.id, key: $0, name: c.name, title: c.title) } }
                    .filter { $0.key < 60000 && !$0.id.hasPrefix("Jade_") }
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            }
            champions = list
            championsByName = Dictionary(list.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        } catch {
            championsError = error.localizedDescription
        }
        loadingChampions = false
    }

    private func loadSkins() async {
        do {
            async let ids: [String: String] = DiskCache.value("skin_ids") {
                try await fetchJSON(Catalog.skinIdsURL)
            }
            async let paths: [String: String] = DiskCache.value("repo_files") {
                let tree: RepoTree = try await fetchJSON(Catalog.treeURL)
                var map: [String: String] = [:]
                for entry in tree.tree where entry.type == "blob" && entry.path.hasPrefix("skins/") {
                    // Paths are id-based, e.g. "skins/222/222020/222025/222025.fantome";
                    // the file name stem is the skin id.
                    let file = entry.path.split(separator: "/").last.map(String.init) ?? ""
                    for ext in [".fantome", ".zip"] where file.hasSuffix(ext) {
                        let stem = String(file.dropLast(ext.count))
                        if !stem.isEmpty, stem.allSatisfy(\.isNumber) { map[stem] = entry.path }
                    }
                }
                return map
            }
            let (idMap, pathMap) = try await (ids, paths)
            skinIds = Dictionary(uniqueKeysWithValues: idMap.compactMap { k, v in Int(k).map { ($0, v) } })
            repoPaths = Dictionary(uniqueKeysWithValues: pathMap.compactMap { k, v in Int(k).map { ($0, v) } })
            buildIndexes()
            skinsReady = true
        } catch {
            skinsError = error.localizedDescription
        }
    }

    private func loadChromas() async {
        let info: [String: ChromaInfo]? = try? await DiskCache.value("chromas") {
            let file: [String: CDragonSkin] = try await fetchJSON(Catalog.chromasURL)
            var map: [String: ChromaInfo] = [:]
            for skin in file.values {
                for chroma in skin.chromas ?? [] {
                    map[String(chroma.id)] = ChromaInfo(colors: chroma.colors ?? [], parentId: skin.id)
                }
            }
            return map
        }
        chromas = Dictionary(uniqueKeysWithValues: (info ?? [:]).compactMap { k, v in Int(k).map { ($0, v) } })
        groupCache = [:]
        chromasReady = true
    }

    private func buildIndexes() {
        nameToId = [:]
        champNameToId = [:]
        groupCache = [:]
        idsByChampion = Dictionary(grouping: skinIds.keys, by: { $0 / 1000 })
        for (id, name) in skinIds.sorted(by: { $0.key < $1.key }) {
            if nameToId[name] == nil { nameToId[name] = id }
            let key = "\(id / 1000):\(name)"
            if champNameToId[key] == nil { champNameToId[key] = id }
        }
    }

    // MARK: Lookups

    func champion(named name: String) -> Champion? { championsByName[name] }

    func avatarURL(_ championId: String) -> URL? {
        URL(string: "https://ddragon.leagueoflegends.com/cdn/\(ddragonVersion)/img/champion/\(championId).png")
    }

    func splashURL(_ championId: String, num: Int) -> URL? {
        URL(string: "https://ddragon.leagueoflegends.com/cdn/img/champion/splash/\(championId)_\(num).jpg")
    }

    func skins(for champion: Champion) -> [Skin] {
        let repoName = skinIds[champion.key * 1000] ?? champion.name
        return (idsByChampion[champion.key] ?? []).compactMap { id -> Skin? in
            guard id % 1000 != 0, let name = skinIds[id] else { return nil }
            // Chromas of the default skin are not applicable skins.
            if let info = chromas[id], info.parentId % 1000 == 0 { return nil }
            return Skin(id: id, name: name, championId: champion.id, championName: repoName)
        }
        .sorted { $0.num < $1.num }
    }

    func groups(for champion: Champion) -> [SkinGroup] {
        if let cached = groupCache[champion.key] { return cached }
        let result = computeGroups(for: champion)
        // Before chromas arrive the grouping is provisional; don't keep it.
        if chromasReady && skinsReady { groupCache[champion.key] = result }
        return result
    }

    private func computeGroups(for champion: Champion) -> [SkinGroup] {
        let flat = skins(for: champion)
        guard !chromas.isEmpty else { return flat.map { SkinGroup(base: $0, chromas: []) } }

        let byId = Dictionary(uniqueKeysWithValues: flat.map { ($0.id, $0) })
        var groups: [Int: SkinGroup] = [:]
        var orphans: [Chroma] = []
        for skin in flat {
            guard let info = chromas[skin.id] else {
                groups[skin.id] = SkinGroup(base: skin, chromas: [])
                continue
            }
            let parentName = byId[info.parentId]?.name ?? Catalog.stripVariant(skin.name)
            let chroma = Chroma(skin: skin, parentName: parentName, colors: info.colors)
            if groups[info.parentId] != nil {
                groups[info.parentId]!.chromas.append(chroma)
            } else {
                orphans.append(chroma)
            }
        }
        for chroma in orphans {
            if let parent = chromas[chroma.id]?.parentId, groups[parent] != nil {
                groups[parent]!.chromas.append(chroma)
            } else {
                groups[chroma.id] = SkinGroup(base: chroma.skin, chromas: [])
            }
        }
        return groups.values
            .map { g in SkinGroup(base: g.base, chromas: g.chromas.sorted { $0.skin.num < $1.skin.num }) }
            .sorted { $0.base.num < $1.base.num }
    }

    /// For a downloaded chroma: its colors and the name of the skin it belongs to.
    func chromaInfo(forSkinNamed name: String) -> (colors: [String], parentName: String)? {
        guard let id = nameToId[name], let info = chromas[id] else { return nil }
        return (info.colors, skinIds[info.parentId] ?? Catalog.stripVariant(name))
    }

    /// Splash number to show for a skin name. Chromas have no splash of their
    /// own, so they resolve to their base skin.
    func splashNum(forSkinNamed name: String) -> Int? {
        guard let id = nameToId[name] else { return nil }
        if let base = Catalog.variantBase(name), let baseId = champNameToId["\(id / 1000):\(base)"] {
            return baseId % 1000
        }
        return id % 1000
    }

    func splashNum(for skin: Skin) -> Int {
        guard let base = Catalog.variantBase(skin.name),
              let baseId = champNameToId["\(skin.id / 1000):\(base)"] else { return skin.num }
        return baseId % 1000
    }

    func downloadURL(for skin: Skin) -> URL? {
        guard let path = repoPaths[skin.id] else { return nil }
        let encoded = path.split(separator: "/")
            .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? String($0) }
            .joined(separator: "/")
        return URL(string: "https://raw.githubusercontent.com/Alban1911/LeagueSkins/main/\(encoded)")
    }

    func isAvailable(_ skin: Skin) -> Bool {
        repoPaths.isEmpty || repoPaths[skin.id] != nil
    }

    /// "Base Name (Variant)" -> "Base Name".
    nonisolated static func variantBase(_ name: String) -> String? {
        guard name.hasSuffix(")"), let open = name.range(of: " (", options: .backwards) else { return nil }
        let base = String(name[..<open.lowerBound]).trimmingCharacters(in: .whitespaces)
        return base.isEmpty ? nil : base
    }

    nonisolated static func stripVariant(_ name: String) -> String { variantBase(name) ?? name }
}

// MARK: Network and cache

private struct ChampionFile: Decodable {
    struct Entry: Decodable { let id: String; let key: String; let name: String; let title: String }
    let data: [String: Entry]
}

private struct RepoTree: Decodable {
    struct Entry: Decodable { let path: String; let type: String }
    let tree: [Entry]
}

private struct CDragonSkin: Decodable {
    struct C: Decodable { let id: Int; let colors: [String]? }
    let id: Int
    let chromas: [C]?
}

func fetchJSON<T: Decodable>(_ url: URL) async throws -> T {
    var request = URLRequest(url: url, timeoutInterval: 30)
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    let (data, response) = try await URLSession.shared.data(for: request)
    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
        throw CommandError(message: "\(url.host() ?? "server") returned HTTP \(http.statusCode)")
    }
    return try JSONDecoder().decode(T.self, from: data)
}

/// JSON values kept in ~/Library/Caches for a day. A failed refresh falls back
/// to the stale copy, so the app keeps working offline or when GitHub rate
/// limits the tree API.
enum DiskCache {
    static let ttl: TimeInterval = 24 * 60 * 60

    private struct Entry<T: Codable>: Codable { let savedAt: Date; let value: T }

    static func value<T: Codable>(_ key: String, fetch: () async throws -> T) async throws -> T {
        let url = Paths.ensured(Paths.cacheDir).appendingPathComponent("\(key).json")
        let stale = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Entry<T>.self, from: $0) }
        if let stale, Date().timeIntervalSince(stale.savedAt) < ttl {
            return stale.value
        }
        do {
            let fresh = try await fetch()
            if let data = try? JSONEncoder().encode(Entry(savedAt: Date(), value: fresh)) {
                try? data.write(to: url, options: .atomic)
            }
            return fresh
        } catch {
            if let stale { return stale.value }
            throw error
        }
    }
}
