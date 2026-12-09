import Foundation
import Observation

enum PatcherStatus: Equatable {
    case idle, importing, buildingOverlay, waitingForGame, foundGame, scanning, patching, inGame, gameExited
    case error(String)

    var isActive: Bool {
        switch self {
        case .idle, .error: false
        default: true
        }
    }

    /// Maps a "Status: ..." line from mod-tools runoverlay.
    init?(patcherLine line: String) {
        guard line.hasPrefix("Status: ") else { return nil }
        switch line.dropFirst("Status: ".count) {
        case "Waiting for league match to start": self = .waitingForGame
        case "Found League": self = .foundGame
        case "Scanning", "Wait initialized", "Saving", "Wait patchable": self = .scanning
        case "Patching": self = .patching
        case "Waiting for exit": self = .inGame
        case "League exited": self = .gameExited
        default: return nil
        }
    }
}

struct ModToApply: Sendable {
    let path: String
    /// Skin number the mod replaces in game; 0 is the default skin.
    let target: Int
    /// Already in the form mkoverlay reads, made by soin for this game
    /// version: linked in place instead of imported (voice packs are GBs).
    var prepared = false
    /// Shown when two mods conflict.
    var title = ""
    /// Overrides earlier mods that change the same files: the user chose it.
    var wins = false
}

/// Two selected mods change the same game files and neither was chosen yet.
struct ModConflict: Error, Equatable, Sendable {
    /// Paths of the two mods, as in ModToApply.
    let first: String, second: String
    let firstTitle: String, secondTitle: String
}

/// Collects the "Conflict: <a> <b>" line mkoverlay prints before failing.
private final class ConflictLine: @unchecked Sendable {
    private let lock = NSLock()
    private var names: (String, String)?
    func feed(_ line: String) {
        guard line.hasPrefix("Conflict: ") else { return }
        let parts = line.dropFirst("Conflict: ".count).split(separator: " ")
        guard parts.count == 2 else { return }
        lock.withLock { names = (String(parts[0]), String(parts[1])) }
    }
    var value: (String, String)? { lock.withLock { names } }
}

/// Builds the overlay as the user, then runs the patcher through the root helper.
@MainActor
@Observable
final class Patcher {
    private(set) var status: PatcherStatus = .idle
    /// Share of the overlay build done (0...1), while importing and building.
    private(set) var progress: Double?
    /// The last apply stopped on two mods that change the same files.
    var conflict: ModConflict?

    @ObservationIgnored private var running: Process?
    @ObservationIgnored private var runningStdin: FileHandle?
    @ObservationIgnored private var generation = 0
    /// Applies run one at a time: two patchers attached to the same game make
    /// the kernel kill the newer one.
    @ObservationIgnored private let queue = DispatchQueue(label: "soin.patcher")

    /// extras runs on the patcher's queue first and adds its mods to these.
    func apply(_ mods: [ModToApply], gamePath: String,
               extras: @escaping @Sendable () throws -> [ModToApply] = { [] }) {
        generation += 1
        let gen = generation
        status = .importing
        progress = 0
        conflict = nil
        let previous = detachRunning()
        let report: @Sendable (Double) -> Void = { [weak self] value in
            self?.update(gen) { patcher in
                // Lines arrive in order, but never let the bar go back.
                patcher.progress = max(patcher.progress ?? 0, value)
            }
        }

        queue.async { [weak self] in
            Patcher.shutDown(previous)
            do {
                // Before anything is built: an update may have broken the patch.
                try GameCheck.run(gamePath)
                // Language mods first: skins later in the list win over them.
                let all = (try extras()) + mods
                guard !all.isEmpty else {
                    self?.update(gen) { $0.status = .idle; $0.progress = nil }
                    return
                }
                try Patcher.buildOverlay(all, gamePath: gamePath, step: { step in
                    self?.update(gen) { $0.status = step }
                }, progress: report)
                self?.update(gen) { $0.progress = 1 }
                try self?.launch(gen: gen, gamePath: gamePath)
            } catch let conflict as ModConflict {
                self?.update(gen) { $0.status = .idle; $0.progress = nil; $0.conflict = conflict }
            } catch {
                self?.update(gen) { $0.status = .error(error.localizedDescription); $0.progress = nil }
            }
        }
    }

    /// The patcher may take a moment to leave (it finishes a patch in flight
    /// first), so it is waited for off the main thread. A later apply queues
    /// behind this wait.
    func stop() {
        generation += 1
        let previous = detachRunning()
        status = .idle
        progress = nil
        queue.async { Patcher.shutDown(previous) }
    }

    /// Called when the app quits: the patcher exits once its stdin closes, after
    /// letting any in-flight patch land.
    func shutdownForQuit() {
        Patcher.shutDown(detachRunning())
    }

    private func detachRunning() -> (Process, FileHandle?)? {
        defer { running = nil; runningStdin = nil }
        guard let process = running else { return nil }
        return (process, runningStdin)
    }

    nonisolated private func update(_ gen: Int, _ change: @escaping @MainActor (Patcher) -> Void) {
        Task { @MainActor [weak self] in
            guard let self, self.generation == gen else { return }
            change(self)
        }
    }

    /// Asks a patcher to stop (newline, then EOF on stdin) and waits for it.
    /// It runs as root, so it cannot be killed from here; it always honours
    /// stdin, and never leaves while a patch is in flight.
    nonisolated private static func shutDown(_ previous: (Process, FileHandle?)?) {
        guard let (process, stdin) = previous else { return }
        if let stdin {
            try? stdin.write(contentsOf: Data("\n".utf8))
            try? stdin.close()
        }
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    /// Builds the overlay the patcher loads into the game.
    ///
    /// Both steps reuse earlier work: an imported mod is kept under a name
    /// derived from its file and the game version, so an unchanged skin is not
    /// imported again; and the overlay folder is kept, so mod-tools only
    /// rewrites the game files whose content changed (the large map files are
    /// usually untouched between two applies).
    nonisolated private static func buildOverlay(
        _ mods: [ModToApply], gamePath: String, step: (PatcherStatus) -> Void,
        progress: @escaping @Sendable (Double) -> Void
    ) throws {
        let fm = FileManager.default
        // Overlays written before mod-tools cloned the game's WADs are full
        // copies (~8 GB or more); start over once so they become clones.
        let cloneMarker = Paths.overlay.appendingPathComponent(".clones")
        if !fm.fileExists(atPath: cloneMarker.path) {
            try? fm.removeItem(at: Paths.overlay)
        }
        try fm.createDirectory(at: Paths.installed, withIntermediateDirectories: true)
        try fm.createDirectory(at: Paths.overlay, withIntermediateDirectories: true)
        fm.createFile(atPath: cloneMarker.path, contents: Data())
        try Data().write(to: Paths.config)

        let stamp = ImportCache.gameStamp(gamePath)
        let names = mods.map { mod in
            mod.prepared
                ? ImportCache.name(for: mod.path + "/META/info.json", gameStamp: stamp)
                : ImportCache.name(for: mod.path, gameStamp: stamp)
        }
        ImportCache.prune(keeping: Set(names), gameStamp: stamp)

        for (mod, name) in zip(mods, names) where mod.prepared {
            let link = Paths.installed.appendingPathComponent(name)
            if (try? fm.destinationOfSymbolicLink(atPath: link.path)) != mod.path {
                try? fm.removeItem(at: link)
                try fm.createSymbolicLink(atPath: link.path, withDestinationPath: mod.path)
            }
        }

        // Import what is not cached yet, several at a time.
        let missing = Array(Set(zip(mods, names)
            .filter { !$0.0.prepared }
            .map { ($0.0.path, $0.1) }
            .filter { !fm.fileExists(atPath: Paths.installed.appendingPathComponent($0.1).path) }
            .map { ImportJob(source: $0.0, name: $0.1) }))
        // One bar for the whole build. Imports, when there are any, are the
        // slow part; then mkoverlay reads the mods and writes the game files.
        let share = OverlayProgress(importing: missing.count)
        let failures = Failures()
        let imported = Counter()
        DispatchQueue.concurrentPerform(iterations: missing.count) { i in
            let job = missing[i]
            do {
                try runModTools(["import", job.source, Paths.installed.appendingPathComponent(job.name).path,
                                 "--game:\(gamePath)"])
            } catch {
                failures.add(error)
            }
            progress(share.value(imported: imported.increment()))
        }
        if let error = failures.first { throw error }

        step(.buildingOverlay)
        let conflictLine = ConflictLine()
        do {
            try runModTools(["mkoverlay", Paths.installed.path, Paths.overlay.path, "--game:\(gamePath)",
                             "--mods:" + names.joined(separator: "/"),
                             "--targets:" + mods.map { String($0.target) }.joined(separator: "/"),
                             "--yielding:" + zip(mods, names).filter { $0.0.prepared }.map(\.1).joined(separator: "/"),
                             "--winning:" + zip(mods, names).filter { $0.0.wins }.map(\.1).joined(separator: "/")]
            ) { line in
                conflictLine.feed(line)
                if let value = share.value(overlayLine: line) { progress(value) }
            }
        } catch let error as CommandError where error.message.lowercased().contains("conflict") {
            let byName = Dictionary(zip(names, mods), uniquingKeysWith: { a, _ in a })
            if let (a, b) = conflictLine.value, let first = byName[a], let second = byName[b] {
                throw ModConflict(first: first.path, second: second.path,
                                  firstTitle: first.title, secondTitle: second.title)
            }
            throw CommandError(message: "Two selected mods change the same game files, for example two skins for one champion. Deselect one and try again.")
        }
    }

    nonisolated private func launch(gen: Int, gamePath: String) throws {
        try Helper.ensureInstalled()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = ["-n", Helper.path, "runoverlay", Paths.overlay.path, Paths.config.path,
                             "--game:\(gamePath)", "--opts:none"]
        let input = Pipe(), output = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors

        let lines = LineSplitter { [weak self] line in
            if let status = PatcherStatus(patcherLine: line) {
                self?.update(gen) { $0.status = status }
            }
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

        process.terminationHandler = { [weak self] finished in
            let code = finished.terminationStatus
            let detail = lastError.value
            self?.update(gen) { patcher in
                patcher.running = nil
                patcher.runningStdin = nil
                if code == 0 {
                    patcher.status = .idle
                } else if detail.contains("password is required") {
                    patcher.status = .error("The game patcher is not allowed to run. Restart soin to reinstall it.")
                } else {
                    patcher.status = .error("Patcher stopped unexpectedly (exit \(code))" + (detail.isEmpty ? "" : ": \(detail)"))
                }
            }
        }

        try process.run()
        let stdin = input.fileHandleForWriting
        update(gen) { patcher in
            patcher.running = process
            patcher.runningStdin = stdin
            patcher.status = .waitingForGame
            patcher.progress = nil
        }
        // A newer apply or a stop may have happened while this one was
        // starting; hand the new process straight to the shutdown path then.
        Task { @MainActor [weak self] in
            guard let self, self.generation != gen else { return }
            if self.running === process { _ = self.detachRunning() }
            self.queue.async { Patcher.shutDown((process, stdin)) }
        }
    }
}

/// Splits a byte stream into lines across reads.
final class LineSplitter: @unchecked Sendable {
    private var buffer = Data()
    private let lock = NSLock()
    private let onLine: (String) -> Void

    init(onLine: @escaping (String) -> Void) { self.onLine = onLine }

    func feed(_ data: Data) {
        lock.lock()
        buffer.append(data)
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            lines.append(String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self))
            buffer.removeSubrange(buffer.startIndex...newline)
        }
        lock.unlock()
        lines.forEach(onLine)
    }
}

/// Keeps the last non-empty line written to a stream.
final class LastLine: @unchecked Sendable {
    private let lock = NSLock()
    private var last = ""
    private lazy var splitter = LineSplitter { [unowned self] line in
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        self.lock.lock(); self.last = trimmed; self.lock.unlock()
    }

    func feed(_ data: Data) { splitter.feed(data) }

    var value: String {
        lock.lock(); defer { lock.unlock() }
        return last
    }
}

/// Turns the build's steps into one share of the whole, 0...1.
struct OverlayProgress: Sendable {
    /// Imports still to make before the overlay is built.
    let importing: Int

    /// Where reading the mods and writing the game files start: imports take
    /// the first half when there are any.
    private var readingStart: Double { importing > 0 ? 0.5 : 0 }
    private var writingStart: Double { readingStart + (1 - readingStart) * 0.25 }

    func value(imported: Int) -> Double {
        guard importing > 0 else { return 0 }
        return readingStart * Double(min(imported, importing)) / Double(importing)
    }

    /// Reads a "Progress: reading|writing <done> <total>" line from mkoverlay.
    func value(overlayLine line: String) -> Double? {
        let parts = line.split(separator: " ")
        guard parts.count == 4, parts[0] == "Progress:",
              let done = Double(parts[2]), let total = Double(parts[3]) else { return nil }
        let fraction = total > 0 ? min(done / total, 1) : 1
        switch parts[1] {
        case "reading": return readingStart + (writingStart - readingStart) * fraction
        case "writing": return writingStart + (1 - writingStart) * fraction
        default: return nil
        }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count }
}

private struct ImportJob: Hashable {
    let source: String
    let name: String
}

private final class Failures: @unchecked Sendable {
    private let lock = NSLock()
    private var errors: [Error] = []
    func add(_ error: Error) { lock.lock(); errors.append(error); lock.unlock() }
    var first: Error? { lock.lock(); defer { lock.unlock() }; return errors.first }
}

/// Whether the patcher can hook the installed League build, found without
/// the game running: mod-tools runs the patcher's own scan on the game's
/// executable. A League update can move what the patcher looks for.
enum GameCheck {
    struct Unsupported: LocalizedError {
        let version: String
        let reason: String
        var errorDescription: String? {
            "League \(version) isn't supported by soin's patcher yet, so skins would not load in game (\(reason)). Wait for a soin update."
        }
    }

    nonisolated static func version(_ gamePath: String) -> String {
        let plist = URL(fileURLWithPath: "\(gamePath)/LeagueofLegends.app/Contents/Info.plist")
        let info = NSDictionary(contentsOf: plist)
        return info?["CFBundleShortVersionString"] as? String ?? "this version"
    }

    nonisolated static func run(_ gamePath: String) throws {
        do {
            try runModTools(["checkgame", gamePath])
        } catch let error as CommandError {
            throw Unsupported(version: version(gamePath), reason: error.message)
        }
    }
}

/// Imported mods in Paths.installed, named after what they were built from.
enum ImportCache {
    /// Unused imports are kept this long, so switching skins back and forth
    /// does not import them again.
    static let keepUnused: TimeInterval = 14 * 24 * 60 * 60

    /// Changes when League or mod-tools is updated, which invalidates every
    /// import: mod-tools optimizes mods against the installed game files.
    static func gameStamp(_ gamePath: String) -> String {
        let files = ["\(gamePath)/LeagueofLegends.app/Contents/MacOS/LeagueofLegends", Paths.modTools.path]
        return files.map(fingerprint).joined(separator: "|")
    }

    /// A name made of hex digits only: mkoverlay separates names with '/'.
    /// It starts with a short hash of the game stamp, so imports made for an
    /// older game or mod-tools are told apart and removed at once.
    static func name(for source: String, gameStamp: String) -> String {
        "i" + stampPrefix(gameStamp) + stableHash("\(source)\n\(fingerprint(source))\n\(gameStamp)")
    }

    static func stampPrefix(_ gameStamp: String) -> String {
        String(stableHash(gameStamp).prefix(8))
    }

    static func fingerprint(_ path: String) -> String {
        let attrs = (try? FileManager.default.attributesOfItem(atPath: path)) ?? [:]
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? -1
        let date = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(size):\(date)"
    }

    /// FNV-1a, 64 bit, twice with different seeds: stable across launches,
    /// unlike Hasher, and plenty for telling a few hundred files apart.
    static func stableHash(_ text: String) -> String {
        func fnv(_ seed: UInt64) -> UInt64 {
            var h = seed
            for byte in text.utf8 { h = (h ^ UInt64(byte)) &* 0x100000001b3 }
            return h
        }
        return String(format: "%016llx%016llx", fnv(0xcbf29ce484222325), fnv(0x84222325cbf29ce4))
    }

    /// Marks the imports in use as fresh and removes the ones unused for a
    /// while, plus leftovers from older versions and interrupted imports.
    static func prune(keeping used: Set<String>, gameStamp: String, in folder: URL = Paths.installed) {
        let fm = FileManager.default
        let now = Date()
        let current = "i" + stampPrefix(gameStamp)
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] {
            let url = folder.appendingPathComponent(name)
            if used.contains(name) {
                try? fm.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
                continue
            }
            let date = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date ?? .distantPast
            // Made for this game and these tools; anything else can't be used again.
            let reusable = name.hasPrefix(current) && name.count == current.count + 32 && !name.hasSuffix(".tmp")
            if !reusable || now.timeIntervalSince(date) > keepUnused {
                try? fm.removeItem(at: url)
            }
        }
    }
}
