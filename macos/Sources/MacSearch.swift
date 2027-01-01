import AppKit
import SwiftUI

@main
struct MacSearchApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        MenuBarExtra("Mac Search", systemImage: "magnifyingglass.circle.fill") {
            SearchView(model: delegate.search).frame(width: 740, height: 550)
        }.menuBarExtraStyle(.window).commands {
            // Without a window scene, SwiftUI leaves these out.
            CommandGroup(replacing: .saveItem) {
                Button("Close") { NSApp.keyWindow?.performClose(nil) }.keyboardShortcut("w")
            }
            CommandGroup(after: .toolbar) {
                Button("Toggle Full Screen") { NSApp.keyWindow?.toggleFullScreen(nil) }.keyboardShortcut("f", modifiers: [.control, .command])
            }
        }
    }
}

/// Shows the search window when the app is opened, or opened again. A full menu bar can hide
/// the icon, behind a notch for example, so the icon must not be the only way in.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let search = SearchModel()
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) { show() }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        show()
        return false
    }

    private func show() {
        if window == nil {
            let root = NSHostingController(rootView: SearchView(model: search))
            root.sizingOptions = [.minSize]
            let made = NSWindow(contentViewController: root)
            made.title = "Mac Search"
            made.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            made.collectionBehavior.insert(.fullScreenPrimary)
            made.isReleasedWhenClosed = false
            made.delegate = self
            var size = NSSize(width: 1100, height: 720)
            if let screen = NSScreen.main {
                let room = made.contentRect(forFrameRect: screen.visibleFrame).size
                size = NSSize(width: min(size.width, room.width), height: min(size.height, room.height))
            }
            made.setContentSize(size)
            made.center()
            // Remembers the size and place from now on.
            made.setFrameAutosaveName("search")
            window = made
        }
        // In the Dock and the app switcher while the window is open.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.deminiaturize(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) { NSApp.setActivationPolicy(.accessory) }
}
