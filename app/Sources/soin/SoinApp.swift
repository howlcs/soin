import AppKit
import SwiftUI

@main
struct SoinApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("soin", id: "main") {
            ContentView()
                .environment(delegate.model)
                .frame(minWidth: 900, minHeight: 600)
        }
        .defaultSize(width: 1180, height: 760)
        .windowResizability(.contentMinSize)
        // Same toolbar height on every page, with or without a search field,
        // so the sidebar does not jump when switching pages.
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .sidebar) {}
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Scroll bars over the content, even with a mouse: classic ones take
        // width from pages that scroll, so grids reflowed from page to page.
        var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["AppleShowScrollBars"] = "WhenScrolling"
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Splash art and avatars are fetched again and again while browsing.
        URLCache.shared = URLCache(memoryCapacity: 16 << 20, diskCapacity: 256 << 20)
        model.start()

        // Ask for the admin password now rather than in the middle of an apply:
        // install or refresh the patcher helper when it is missing or older
        // than the bundled mod-tools. Nothing is asked when it is up to date.
        if Helper.state() != .ready || Helper.userFoldersNeedRepair {
            Task.detached {
                do { try Helper.ensureInstalled() } catch {
                    await MainActor.run { self.model.report(error) }
                }
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        model.checkGame()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        ChildProcesses.terminateAll()
        model.patcher.shutdownForQuit()
    }
}
