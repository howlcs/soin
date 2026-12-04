import Foundation
import Testing
@testable import soin

@Suite struct HelperTests {
    @Test func userNamesSafeForSudoers() {
        #expect(Helper.isValidUserName("raphcens"))
        #expect(Helper.isValidUserName("first.last-2"))
        #expect(!Helper.isValidUserName(""))
        #expect(!Helper.isValidUserName("root"))
        #expect(!Helper.isValidUserName("a b"))
        #expect(!Helper.isValidUserName("x,ALL"))
        #expect(!Helper.isValidUserName("x\nALL ALL=(ALL) ALL"))
        #expect(!Helper.isValidUserName("é"))
    }

    @Test func ruleOnlyAllowsTheOverlay() {
        #expect(Helper.sudoersRule(user: "someone") ==
                "someone ALL=(root) NOPASSWD: /Library/PrivilegedHelperTools/com.raphcens.soin.mod-tools runoverlay *\n")
    }

    @Test func sudoersFileIsNotSkipped() {
        let name = URL(fileURLWithPath: Helper.sudoersPath).lastPathComponent
        #expect(!name.contains(".") && !name.hasSuffix("~"))
    }
}

@Suite struct LibraryTests {
    @Test func namesStayInsideTheSkinsFolder() throws {
        #expect(try Library.component("K/DA Kai'Sa") == "K%2FDA Kai'Sa")
        #expect(try Library.component("../x") == "..%2Fx")
        #expect(throws: CommandError.self) { try Library.component("..") }
        #expect(throws: CommandError.self) { try Library.component(".") }
        #expect(throws: CommandError.self) { try Library.component("") }
        #expect(Library.decode("K%2FDA Kai'Sa") == "K/DA Kai'Sa")
    }

    @Test func onlyTheSkinRepositoryIsDownloadedFrom() async {
        for url in ["https://example.com/a.zip", "http://raw.githubusercontent.com/a.zip"] {
            let request = DownloadRequest(url: URL(string: url)!, championName: "A", skinName: "B")
            await #expect(throws: CommandError.self) { try await Library.fetchSkin(request) }
        }
    }

    @Test func customImportRejectsOtherFiles() {
        #expect(throws: CommandError.self) {
            try Library.importCustomFile(URL(fileURLWithPath: "/tmp/notamod.txt"))
        }
    }
}

@Suite struct PatcherTests {
    @Test func statusLines() {
        #expect(PatcherStatus(patcherLine: "Status: Waiting for league match to start") == .waitingForGame)
        #expect(PatcherStatus(patcherLine: "Status: Found League") == .foundGame)
        #expect(PatcherStatus(patcherLine: "Status: Wait patchable") == .scanning)
        #expect(PatcherStatus(patcherLine: "Status: Patching") == .patching)
        #expect(PatcherStatus(patcherLine: "Status: Waiting for exit") == .inGame)
        #expect(PatcherStatus(patcherLine: "Status: League exited") == .gameExited)
        #expect(PatcherStatus(patcherLine: "[patcher] runoverlay: START") == nil)
        #expect(PatcherStatus(patcherLine: "Status: something new") == nil)
    }

    @Test func lineSplitterJoinsPartialReads() {
        var lines: [String] = []
        let splitter = LineSplitter { lines.append($0) }
        splitter.feed(Data("Status: Pat".utf8))
        splitter.feed(Data("ching\nStatus: League exited\nhalf".utf8))
        #expect(lines == ["Status: Patching", "Status: League exited"])
    }
}

@Suite struct CatalogTests {
    @Test func variantNames() {
        #expect(Catalog.variantBase("Blood Moon Aatrox (Ruby)") == "Blood Moon Aatrox")
        #expect(Catalog.variantBase("Blood Moon Aatrox") == nil)
        #expect(Catalog.stripVariant("Star Guardian Jinx (Pearl)") == "Star Guardian Jinx")
    }

    @Test func gamePathAcceptsAppOrGameFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("soin-test-\(UUID().uuidString)")
        let game = root.appendingPathComponent("League.app/Contents/LoL/Game")
        try FileManager.default.createDirectory(at: game.appendingPathComponent("LeagueofLegends.app"),
                                                withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let expected = game.resolvingSymlinksInPath().path
        #expect(AppModel.resolveGamePath(root.appendingPathComponent("League.app").path) == expected)
        #expect(AppModel.resolveGamePath(game.path) == expected)
        #expect(AppModel.resolveGamePath(root.path) == nil)
    }
}

@Suite struct ImportCacheTests {
    @Test func namesAreStableAndSafeForMkoverlay() {
        let a = ImportCache.name(for: "/x/K%2FDA Ahri.zip", gameStamp: "1:2|3:4")
        #expect(a == ImportCache.name(for: "/x/K%2FDA Ahri.zip", gameStamp: "1:2|3:4"))
        #expect(a.count == 41 && a.hasPrefix("i" + ImportCache.stampPrefix("1:2|3:4")))
        let hex = a.dropFirst().allSatisfy { $0.isHexDigit }
        #expect(hex)
    }

    @Test func gameUpdateChangesTheName() {
        #expect(ImportCache.name(for: "/x/a.zip", gameStamp: "1:2")
                != ImportCache.name(for: "/x/a.zip", gameStamp: "1:3"))
    }
}

@Suite struct OverlayProgressTests {
    @Test func importsThenReadingThenWriting() {
        let p = OverlayProgress(importing: 4)
        #expect(p.value(imported: 0) == 0)
        #expect(p.value(imported: 4) == 0.5)
        #expect(p.value(overlayLine: "Progress: reading 0 2") == 0.5)
        #expect(p.value(overlayLine: "Progress: writing 0 10") == 0.625)
        #expect(p.value(overlayLine: "Progress: writing 10 10") == 1)
        #expect(p.value(overlayLine: "Writing wad: DATA/x.wad.client") == nil)
    }

    @Test func withoutImportsTheOverlayIsTheWholeBar() {
        let p = OverlayProgress(importing: 0)
        #expect(p.value(overlayLine: "Progress: reading 0 3") == 0)
        #expect(p.value(overlayLine: "Progress: writing 0 0") == 1)
        #expect(p.value(overlayLine: "Progress: writing 1 4")! > 0.25)
    }
}

@Suite struct StorageTests {
    @Test func clonesOnlyCountWhatTheyDontShare() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("soin-size-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = dir.appendingPathComponent("a")
        try Data(repeating: 7, count: 1 << 20).write(to: original)
        let clone = dir.appendingPathComponent("b")
        #expect(copyfile(original.path, clone.path, nil, copyfile_flags_t(COPYFILE_CLONE_FORCE)) == 0)
        let size = Paths.size(of: dir)
        // Both files share the same blocks: neither has private bytes.
        #expect(size < 1 << 20)
        #expect(Paths.privateSize(original.path) != nil)
    }

    @Test func importsOfAnotherGameArePrunedAtOnce() throws {
        let stamp = "1:2|3:4"
        let keep = ImportCache.name(for: "/x/a.zip", gameStamp: stamp)
        let unusedSameGame = ImportCache.name(for: "/x/b.zip", gameStamp: stamp)
        let otherGame = ImportCache.name(for: "/x/a.zip", gameStamp: "9:9|3:4")
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("soin-prune-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: folder) }
        let made = [keep, unusedSameGame, otherGame].map { folder.appendingPathComponent($0) }
        for url in made { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        ImportCache.prune(keeping: [keep], gameStamp: stamp, in: folder)
        #expect(fm.fileExists(atPath: made[0].path))
        #expect(fm.fileExists(atPath: made[1].path))
        #expect(!fm.fileExists(atPath: made[2].path))
    }
}
