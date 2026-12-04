import Foundation

/// Where soin keeps its files. Same layout as the earlier versions, so existing
/// downloads are picked up as they are.
enum Paths {
    static let dataDir: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("com.raphcens.soin", isDirectory: true)

    static let cacheDir: URL = FileManager.default
        .urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("com.raphcens.soin", isDirectory: true)

    static var skins: URL { ensured(dataDir.appendingPathComponent("skins", isDirectory: true)) }
    static var customs: URL { ensured(dataDir.appendingPathComponent("customs", isDirectory: true)) }
    static var installed: URL { dataDir.appendingPathComponent("installed", isDirectory: true) }
    static var overlay: URL { dataDir.appendingPathComponent("overlay", isDirectory: true) }
    static var config: URL { dataDir.appendingPathComponent("config") }

    /// mod-tools ships next to the app binary. When running unbundled during
    /// development, SOIN_MOD_TOOLS points at a build of it.
    static var modTools: URL {
        if let env = ProcessInfo.processInfo.environment["SOIN_MOD_TOOLS"] {
            return URL(fileURLWithPath: env)
        }
        return Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("mod-tools")
    }

    @discardableResult
    static func ensured(_ url: URL) -> URL {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Disk space the regular files under a folder take. Overlay files are
    /// APFS clones of the game's files, so only the blocks they don't share
    /// with the game are counted; elsewhere this is the plain allocated size.
    static func size(of url: URL) -> Int64 {
        guard let walker = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]
        ) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in walker {
            let values = try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true {
                total += privateSize(file.path) ?? Int64(values?.totalFileAllocatedSize ?? 0)
            }
        }
        return total
    }

    /// Bytes of a file not shared with any clone of it (APFS only).
    static func privateSize(_ path: String) -> Int64? {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        list.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)
        var buffer = [UInt8](repeating: 0, count: 64)
        guard getattrlist(path, &list, &buffer, buffer.count,
                          UInt32(FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW)) == 0 else { return nil }
        return buffer.withUnsafeBytes { raw -> Int64? in
            // Layout: u_int32_t length, attribute_set_t returned, then the value.
            let returned = raw.loadUnaligned(fromByteOffset: 4, as: attribute_set_t.self)
            guard returned.forkattr & attrgroup_t(ATTR_CMNEXT_PRIVATESIZE) != 0 else { return nil }
            return raw.loadUnaligned(fromByteOffset: 4 + MemoryLayout<attribute_set_t>.size, as: Int64.self)
        }
    }
}

/// mod-tools runs soin starts as the user (imports, fonts, voice downloads).
/// They are stopped when soin quits, so none keeps writing to soin's folders
/// behind a later launch. The root patcher is not in here: it stops on its own
/// once its stdin closes.
enum ChildProcesses {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var running: [ObjectIdentifier: Process] = [:]
    nonisolated(unsafe) private static var quitting = false

    /// Starts a process and tracks it until it exits.
    static func run(_ process: Process) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !quitting else { throw CommandError(message: "soin is quitting") }
        let previous = process.terminationHandler
        process.terminationHandler = { finished in
            lock.lock(); running[ObjectIdentifier(finished)] = nil; lock.unlock()
            previous?(finished)
        }
        try process.run()
        running[ObjectIdentifier(process)] = process
    }

    /// Stops every tracked process and refuses new ones.
    static func terminateAll() {
        lock.lock()
        quitting = true
        let processes = Array(running.values)
        lock.unlock()
        for process in processes where process.isRunning { process.terminate() }
    }
}

struct CommandError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Runs a program to completion and returns its output. Both pipes are drained
/// concurrently so a chatty process can never block on a full pipe.
@discardableResult
func runCommand(_ executable: URL, _ arguments: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    let out = Pipe(), err = Pipe()
    process.standardOutput = out
    process.standardError = err
    process.standardInput = FileHandle.nullDevice
    try ChildProcesses.run(process)

    var errData = Data()
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async {
        errData = err.fileHandleForReading.readDataToEndOfFile()
        group.leave()
    }
    let outData = out.fileHandleForReading.readDataToEndOfFile()
    group.wait()
    process.waitUntilExit()
    return (process.terminationStatus,
            String(decoding: outData, as: UTF8.self),
            String(decoding: errData, as: UTF8.self))
}

/// Runs mod-tools as the user and turns a failure into a readable error.
func runModTools(_ arguments: [String]) throws {
    let result = try runCommand(Paths.modTools, arguments)
    guard result.status == 0 else {
        let detail = result.stderr
            .split(separator: "\n")
            .first(where: { $0.hasPrefix("error:") })
            .map { String($0.dropFirst("error:".count)).trimmingCharacters(in: .whitespaces) }
        throw CommandError(message: detail ?? "mod-tools failed (exit \(result.status))")
    }
}

/// Runs mod-tools as the user, handing each stdout line to `onLine` as it comes.
func runModTools(_ arguments: [String], onLine: @escaping @Sendable (String) -> Void) throws {
    let process = Process()
    process.executableURL = Paths.modTools
    process.arguments = arguments
    let output = Pipe(), errors = Pipe()
    process.standardOutput = output
    process.standardError = errors
    process.standardInput = FileHandle.nullDevice
    let lines = LineSplitter(onLine: onLine)
    let outputDone = DispatchSemaphore(value: 0)
    output.fileHandleForReading.readabilityHandler = { handle in
        let data = handle.availableData
        if data.isEmpty { handle.readabilityHandler = nil; outputDone.signal() } else { lines.feed(data) }
    }
    var errData = Data()
    let errDone = DispatchSemaphore(value: 0)
    try ChildProcesses.run(process)
    DispatchQueue.global().async {
        errData = errors.fileHandleForReading.readDataToEndOfFile()
        errDone.signal()
    }
    process.waitUntilExit()
    outputDone.wait()
    errDone.wait()
    guard process.terminationStatus == 0 else {
        let detail = String(decoding: errData, as: UTF8.self)
            .split(separator: "\n")
            .first(where: { $0.hasPrefix("error:") })
            .map { String($0.dropFirst("error:".count)).trimmingCharacters(in: .whitespaces) }
        throw CommandError(message: detail ?? "mod-tools failed (exit \(process.terminationStatus))")
    }
}
