import AppKit
import SwiftUI
import UserNotifications

@main
struct MacSearchApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        MenuBarExtra {
            delegate.searchView.frame(width: 740, height: 550)
        } label: { MenuIcon(agents: delegate.agents) }.menuBarExtraStyle(.window).commands {
            // Without a window scene, SwiftUI leaves these out.
            CommandGroup(replacing: .saveItem) {
                Button("Close") { NSApp.keyWindow?.performClose(nil) }.keyboardShortcut("w")
            }
            CommandGroup(after: .toolbar) {
                Button("Toggle Full Screen") { NSApp.keyWindow?.toggleFullScreen(nil) }.keyboardShortcut("f", modifiers: [.control, .command])
            }
            CommandGroup(before: .windowList) {
                Button("Agents") { delegate.showAgents() }.keyboardShortcut("a", modifiers: [.shift, .command])
            }
        }
    }
}

/// Shows the search window when the app is opened, or opened again. A full menu bar can hide
/// the icon, behind a notch for example, so the icon must not be the only way in.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    let search: SearchModel
    let agents: AgentModel
    private var window: NSWindow?
    private var agentWindow: NSWindow?

    override init() {
        let search = SearchModel()
        self.search = search
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Mac Search")
        agents = AgentModel(folder: folder) { search.places() }
        super.init()
    }

    var searchView: SearchView { SearchView(model: search, agents: agents) { [weak self] in self?.showAgents() } }

    func applicationWillTerminate(_ notification: Notification) { DocumentTracer.sweep() }

    func applicationDidFinishLaunching(_ notification: Notification) {
        DocumentTracer.sweep()
        search.forgotten = { [agents] in agents.withdraw(sources: true) }
        agents.arrived = { [weak self] in self?.tell($0) }
        // Asked for when there is a use for it.
        agents.began = { UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { @Sendable _, _ in } }
        UNUserNotificationCenter.current().delegate = self
        // Whoever is at the Mac after this may not be the one who approved.
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(locked), name: Notification.Name("com.apple.screenIsLocked"), object: nil, suspensionBehavior: .deliverImmediately)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(locked), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        show()
    }

    @objc private func locked() { agents.withdraw(sources: false) }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        show()
        return false
    }

    private func make(_ root: some View, _ title: String, _ wanted: NSSize, _ name: String) -> NSWindow {
        let root = NSHostingController(rootView: root)
        root.sizingOptions = [.minSize]
        let made = NSWindow(contentViewController: root)
        made.title = title
        made.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        made.collectionBehavior.insert(.fullScreenPrimary)
        made.isReleasedWhenClosed = false
        made.delegate = self
        var size = wanted
        if let screen = NSScreen.main {
            let room = made.contentRect(forFrameRect: screen.visibleFrame).size
            size = NSSize(width: min(size.width, room.width), height: min(size.height, room.height))
        }
        made.setContentSize(size)
        made.center()
        // Remembers the size and place from now on.
        made.setFrameAutosaveName(name)
        return made
    }

    private func front(_ window: NSWindow) {
        // In the Dock and the app switcher while a window is open.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.deminiaturize(nil)
        window.makeKeyAndOrderFront(nil)
    }

    private func show() {
        let shown = window ?? make(searchView, "Mac Search", NSSize(width: 1100, height: 720), "search")
        window = shown
        front(shown)
    }

    func showAgents() {
        if agents.request == nil, let first = agents.waiting.first { agents.page = .request(first.id) }
        let shown = agentWindow ?? make(AgentView(model: agents), "Agents", NSSize(width: 1040, height: 680), "agents")
        agentWindow = shown
        front(shown)
    }

    func windowWillClose(_ notification: Notification) {
        let closing = notification.object as? NSWindow
        guard ![window, agentWindow].contains(where: { $0 != nil && $0 !== closing && ($0?.isVisible == true || $0?.isMiniaturized == true) }) else { return }
        NSApp.setActivationPolicy(.accessory)
    }

    // MARK: Telling the user that an agent asks

    /// Says who asks, and not what: notifications also show on a locked screen.
    private func tell(_ name: String) {
        NSApp.requestUserAttention(.informationalRequest)
        let content = UNMutableNotificationContent()
        content.title = "\(name) is asking"
        content.body = "Choose what it may see in Mac Search. Nothing is shared until you do."
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler done: @escaping () -> Void) {
        Task { @MainActor in self.showAgents() }
        done()
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) { done([.banner, .sound]) }
}
