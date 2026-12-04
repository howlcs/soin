import Foundation

/// The one privileged piece of soin.
///
/// Patching the running game needs task_for_pid, which needs root. Instead of
/// running the app as root, a copy of mod-tools is installed once, owned by root,
/// in /Library/PrivilegedHelperTools, with a sudoers rule that lets the current
/// user run exactly `<helper> runoverlay ...` without a password. mod-tools itself
/// refuses every other command when it runs as root.
///
/// The copy is root-owned, so a process running as the user cannot swap it. It
/// is reinstalled (one password prompt, at launch) whenever the bundled
/// mod-tools changes.
enum Helper {
    static let path = "/Library/PrivilegedHelperTools/com.raphcens.soin.mod-tools"
    /// sudo skips files in sudoers.d whose name contains a dot.
    static let sudoersPath = "/etc/sudoers.d/soin"

    enum State: Equatable { case missing, outdated, ready }

    static func state(bundled: URL = Paths.modTools) -> State {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: path) else { return .missing }
        let ownedByRoot = (attrs[.ownerAccountID] as? NSNumber)?.intValue == 0
        guard ownedByRoot,
              fm.fileExists(atPath: sudoersPath),
              fm.contentsEqual(atPath: path, andPath: bundled.path)
        else { return .outdated }
        return .ready
    }

    /// True when a folder soin writes to belongs to someone else, which only
    /// happens after an old version ran as root. Installing fixes it.
    static var userFoldersNeedRepair: Bool {
        [Paths.dataDir, Paths.cacheDir].contains { url in
            guard let owner = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.ownerAccountID] as? NSNumber
            else { return false }
            return owner.uint32Value != getuid()
        }
    }

    /// macOS short names: letters, digits, '_', '-', '.'. Anything else is not
    /// safe to write into a sudoers rule.
    static func isValidUserName(_ name: String) -> Bool {
        !name.isEmpty && name != "root" && name.count <= 64
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_-.".contains($0)) }
    }

    static func sudoersRule(user: String) -> String {
        "\(user) ALL=(root) NOPASSWD: \(path) runoverlay *\n"
    }

    private static let installScript = """
    set -eu
    src="$1"; user="$2"; data="$3"; helper="$4"; rule_file="$5"; rule="$6"
    tmp_rule="$(mktemp /tmp/soin-sudoers.XXXXXX)"
    printf '%s' "$rule" > "$tmp_rule"
    /usr/sbin/visudo -cf "$tmp_rule" >/dev/null
    /bin/mkdir -p /Library/PrivilegedHelperTools
    /usr/bin/install -o root -g wheel -m 0755 "$src" "$helper"
    /usr/bin/install -o root -g wheel -m 0440 "$tmp_rule" "$rule_file"
    /bin/rm -f "$tmp_rule" /etc/sudoers.d/com.raphcens.soin
    # Versions that ran as root left root-owned files in the user's folders,
    # and WebKit caches from the old web interface.
    cache="$7"; home="$8"
    for dir in "$data" "$cache"; do
      if [ -d "$dir" ]; then /usr/sbin/chown -R "$user":staff "$dir"; fi
    done
    /bin/rm -rf "$cache/WebKit" "$home/Library/WebKit/com.raphcens.soin" \
      "$home/Library/Caches/com.zushi.app" "$home/Library/WebKit/com.zushi.app"
    """

    private static let removeScript = """
    set -eu
    /bin/rm -f "$1" "$2"
    """

    /// Only one install at a time: the one at launch and one started by an
    /// Apply must not show two admin prompts.
    private static let installLock = NSLock()

    /// Installs or refreshes the helper unless it is already up to date.
    /// Shows at most one admin prompt, even when called from several places.
    static func ensureInstalled(bundled: URL = Paths.modTools) throws {
        installLock.lock()
        defer { installLock.unlock() }
        guard state(bundled: bundled) != .ready || userFoldersNeedRepair else { return }
        try install(bundled: bundled)
    }

    /// Installs or refreshes the helper. Shows one admin prompt.
    static func install(bundled: URL = Paths.modTools) throws {
        let user = NSUserName()
        guard isValidUserName(user) else { throw CommandError(message: "Unsupported user name") }
        try runAsAdmin(
            script: installScript,
            arguments: [bundled.path, user, Paths.dataDir.path, path, sudoersPath, sudoersRule(user: user),
                        Paths.cacheDir.path, NSHomeDirectory()],
            prompt: "soin needs to install its game patcher."
        )
        guard state(bundled: bundled) == .ready else {
            throw CommandError(message: "The game patcher could not be installed.")
        }
    }

    static func remove() throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) || fm.fileExists(atPath: sudoersPath) else { return }
        try runAsAdmin(script: removeScript, arguments: [path, sudoersPath],
                       prompt: "soin will remove its game patcher.")
    }

    /// Runs a shell script as root through the standard macOS admin prompt.
    /// Arguments reach the script through `quoted form of`, never through
    /// string building.
    private static func runAsAdmin(script: String, arguments: [String], prompt: String) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("soin-helper-\(ProcessInfo.processInfo.processIdentifier)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let scriptURL = dir.appendingPathComponent("run.sh")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)

        let apple = [
            "on run argv",
            "set cmd to \"/bin/sh\"",
            "repeat with i from 2 to count of argv",
            "set cmd to cmd & \" \" & quoted form of (item i of argv)",
            "end repeat",
            "do shell script cmd with prompt (item 1 of argv) with administrator privileges",
            "end run",
        ]
        var args: [String] = []
        for line in apple { args += ["-e", line] }
        args += [prompt, scriptURL.path] + arguments

        let result = try runCommand(URL(fileURLWithPath: "/usr/bin/osascript"), args)
        guard result.status == 0 else {
            if result.stderr.contains("-128") {
                throw CommandError(message: "Admin permission is needed to apply skins in game.")
            }
            throw CommandError(message: "Could not set up the game patcher: \(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }
}
