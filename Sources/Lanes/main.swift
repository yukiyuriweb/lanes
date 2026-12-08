import AppKit

/// A window and its tabs, as saved for the next launch.
struct SavedWindow: Codable {
    var frame: String?   // NSStringFromRect
    var tabs: [String]   // each tab's `SidebarItem.saved`, in tab order
    var selected = 0     // index into tabs

    // Earlier versions had a repository in each tab and saved its path as `repos`; that's what `saved` gives too.
    private enum CodingKeys: String, CodingKey { case frame, tabs = "repos", selected }

    init(frame: String?, tabs: [String], selected: Int = 0) {
        self.frame = frame
        self.tabs = tabs
        self.selected = selected
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controllers: [LanesWindowController] = []
    private var receivedOpenRequest = false
    /// Set once quitting starts, so the windows AppKit closes afterwards don't change the saved state.
    private var isTerminating = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let saved = savedWindows()
        // Earlier versions kept no list of repositories; start it with the ones that were open.
        if !Repositories.isSaved {
            Repositories.add(saved.flatMap(\.tabs).compactMap(SidebarItem.init(saved:)).compactMap {
                if case .repository(let path) = $0, FileManager.default.fileExists(atPath: path) { return path } else { return nil }
            })
        }
        // A window to show while the first repository opens, or if the open panel is cancelled.
        newController().showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        // Defer so a folder passed via `open -a Lanes <dir>` arrives first.
        DispatchQueue.main.async { [self] in
            guard !receivedOpenRequest else { return }
            let args = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-") }
            if !args.isEmpty {
                for arg in args { open(URL(fileURLWithPath: arg)) }
                return
            }
            let existing = saved.compactMap { w -> SavedWindow? in
                var w = w
                let selected = w.tabs.indices.contains(w.selected) ? w.tabs[w.selected] : nil
                w.tabs = w.tabs.filter { tab in
                    switch SidebarItem(saved: tab) {
                    case .activity?, .issues(nil)?: return true
                    case .issues(let path?)?, .repository(let path)?: return FileManager.default.fileExists(atPath: path)
                    case nil: return false
                    }
                }
                w.selected = selected.flatMap(w.tabs.firstIndex(of:)) ?? 0
                return w.tabs.isEmpty ? nil : w
            }
            if !existing.isEmpty {
                restore(existing)
            } else if let first = Repositories.sorted.first {
                controllers.first?.select(.repository(first))
            } else {
                openDocument(nil)
            }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        receivedOpenRequest = true
        for url in urls {
            if url.scheme == "lanes" { openLink(url) } else { open(url) }
        }
    }

    /// Handles `lanes://open?repo=<path>&pr=<number>`: shows the repository and, with `pr`, selects that pull request.
    private func openLink(_ link: URL) {
        let items = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard link.host == "open", let path = items.first(where: { $0.name == "repo" })?.value, !path.isEmpty else { return }
        let pr = items.first { $0.name == "pr" }?.value.flatMap { Int($0) }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        Task.detached {
            let top = Git.topLevel(of: url)
            await MainActor.run {
                guard let controller = self.show(url, topLevel: top), let pr, let top else { return }
                controller.repository(top.standardizedFileURL.path)?.revealPullRequest(pr)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if !isTerminating && controllers.contains(where: { $0.selection != nil }) { saveWindows() }
        isTerminating = true
        return .terminateNow
    }

    @objc func openDocument(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = String(localized: "Choose a Git repository folder")
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }

    /// Shows the repository containing `url`.
    private func open(_ url: URL) {
        Task.detached {
            let top = Git.topLevel(of: url)
            await MainActor.run { _ = self.show(url, topLevel: top) }
        }
    }

    /// Reopens saved windows back to front, so the front window ends up in front.
    private func restore(_ windows: [SavedWindow]) {
        // The startup window takes the first tab.
        var spare = controllers.first { $0.selection == nil }
        for saved in windows.reversed() {
            var tabs: [LanesWindowController] = []
            for tab in saved.tabs {
                let controller = spare ?? newController()
                spare = nil
                if let anchor = tabs.last?.window, let window = controller.window {
                    anchor.addTabbedWindow(window, ordered: .above)
                } else if let frame = saved.frame {
                    controller.window?.setFrame(NSRectFromString(frame), display: false)
                }
                controller.select(SidebarItem(saved: tab))
                controller.showWindow(nil)
                tabs.append(controller)
            }
            tabs[min(saved.selected, tabs.count - 1)].showWindow(nil)
        }
        saveWindows()
    }

    /// Adds the repository whose top-level directory is `top` to the sidebar and shows it: in the window that
    /// shows it already, or else in the front window. Returns that window, or nil if `url` isn't in a repository.
    @discardableResult
    private func show(_ url: URL, topLevel top: URL?) -> LanesWindowController? {
        guard let top else {
            let alert = NSAlert()
            alert.messageText = String(localized: "Not a Git repository")
            alert.informativeText = url.path
            alert.runModal()
            return nil
        }
        let item = SidebarItem.repository(top.standardizedFileURL.path)
        Repositories.add([top.standardizedFileURL.path])
        let controller = controllers.first { $0.selection == item } ?? frontController() ?? newController()
        if controller.selection != item { controller.select(item) }
        controller.showWindow(nil)
        NSDocumentController.shared.noteNewRecentDocumentURL(top)
        saveWindows()
        return controller
    }

    /// The key window's controller, or else the most recently used visible one.
    private func frontController() -> LanesWindowController? {
        NSApp.keyWindow?.windowController as? LanesWindowController
            ?? controllers.last { $0.window?.isVisible == true }
    }

    private func newController() -> LanesWindowController {
        let controller = LanesWindowController()
        if let key = controllers.last(where: { $0.window?.isVisible == true })?.window, let window = controller.window {
            window.setFrame(key.frame, display: false)
            window.setFrameTopLeftPoint(window.cascadeTopLeft(from: NSPoint(x: key.frame.minX, y: key.frame.maxY)))
        }
        controllers.append(controller)
        controller.onSelectionChange = { [weak self] in self?.saveWindows() }
        controller.onOpenInNewTab = { [weak self, weak controller] item in
            guard let self, let controller else { return }
            self.newTab(of: controller, showing: item)
        }
        controller.onClose = { [weak self, weak controller] in
            guard let self, !self.isTerminating else { return }
            // Closing the last window quits the app; save before it goes, so it's restored as it was.
            if !self.controllers.contains(where: { $0 !== controller && $0.selection != nil }) {
                if controller?.selection != nil { self.saveWindows() }
                self.controllers.removeAll { $0 === controller }
                return
            }
            self.controllers.removeAll { $0 === controller }
            self.saveWindows()
        }
        return controller
    }

    private func newTab(of controller: LanesWindowController, showing item: SidebarItem?) {
        guard let anchor = controller.window else { return }
        let tab = newController()
        if let window = tab.window { (anchor.tabGroup?.windows.last ?? anchor).addTabbedWindow(window, ordered: .above) }
        tab.select(item)
        tab.showWindow(nil)
        saveWindows()
    }

    /// File → New Tab, and the + button in the tab bar: a tab showing what the front one shows.
    @objc func newWindowForTab(_ sender: Any?) {
        guard let front = frontController() else { return newWindow(sender) }
        newTab(of: front, showing: front.selection)
    }

    @objc func newWindow(_ sender: Any?) {
        let controller = newController()
        controller.select(frontController()?.selection)
        controller.showWindow(nil)
        saveWindows()
    }

    private func savedWindows() -> [SavedWindow] {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: "openWindows"),
           let windows = try? JSONDecoder().decode([SavedWindow].self, from: data) { return windows }
        // Earlier versions saved only the repositories.
        let repos = defaults.stringArray(forKey: "openRepos") ?? defaults.string(forKey: "lastRepo").map { [$0] } ?? []
        return repos.isEmpty ? [] : [SavedWindow(frame: nil, tabs: repos)]
    }

    /// Remembers the open windows, front to back, with their frames and tabs, so the next launch restores them.
    private func saveWindows() {
        let mine = controllers.compactMap(\.window)
        var groups: [[NSWindow]] = []
        for window in mine where !groups.contains(where: { $0.contains(window) }) {
            groups.append((window.tabGroup?.windows ?? [window]).filter { mine.contains($0) })
        }
        // Front to back by the z-order of each group's visible tab; minimized or hidden ones go last.
        let order = NSApp.orderedWindows
        func rank(_ g: [NSWindow]) -> Int {
            let visible = g.first?.tabGroup?.selectedWindow ?? g.first
            return visible.flatMap { order.firstIndex(of: $0) } ?? Int.max
        }
        let open = groups.sorted { rank($0) < rank($1) }.compactMap { g -> SavedWindow? in
            let tabs = g.filter { ($0.windowController as? LanesWindowController)?.selection != nil }
            guard !tabs.isEmpty else { return nil }
            let selected = g.first?.tabGroup?.selectedWindow ?? g.first
            return SavedWindow(frame: NSStringFromRect((selected ?? tabs[0]).frame),
                               tabs: tabs.map { ($0.windowController as! LanesWindowController).selection!.saved },
                               selected: selected.flatMap(tabs.firstIndex(of:)) ?? 0)
        }
        guard let data = try? JSONEncoder().encode(open) else { return }
        UserDefaults.standard.set(data, forKey: "openWindows")
    }

    /// View → GitHub Activity: shows it in the front window.
    @objc func showGitHubActivity(_ sender: Any?) {
        let controller = frontController() ?? newController()
        if controller.selection != .activity { controller.select(.activity) }
        controller.showWindow(sender)
        saveWindows()
    }

    @objc func bigger(_ sender: Any?) { TextSize.step(1) }
    @objc func smaller(_ sender: Any?) { TextSize.step(-1) }
    @objc func actualSize(_ sender: Any?) { TextSize.reset() }

    @objc func selectTab(_ sender: NSMenuItem) {
        guard let window = NSApp.keyWindow else { return }
        let tabs = window.tabGroup?.windows ?? [window]
        let index = sender.tag == 9 ? tabs.count - 1 : sender.tag - 1
        if index < tabs.count { tabs[index].makeKeyAndOrderFront(nil) }
    }

    private func makeMenu() -> NSMenu {
        let main = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(withTitle: String(localized: "About Lanes"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "Hide Lanes"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: String(localized: "Quit Lanes"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = appMenu

        let fileMenu = NSMenu(title: String(localized: "File"))
        fileMenu.addItem(withTitle: String(localized: "New Window"), action: #selector(newWindow(_:)), keyEquivalent: "n")
        fileMenu.addItem(withTitle: String(localized: "New Tab"), action: #selector(newWindowForTab(_:)), keyEquivalent: "t")
        fileMenu.addItem(withTitle: String(localized: "Open…"), action: #selector(openDocument(_:)), keyEquivalent: "o")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: String(localized: "Reload"), action: #selector(LanesWindowController.reload(_:)), keyEquivalent: "r")
        fileMenu.addItem(withTitle: String(localized: "Ask Gemini to Review"), action: #selector(LanesWindowController.askGeminiToReview(_:)), keyEquivalent: "")
        fileMenu.addItem(withTitle: String(localized: "Ask Codex to Review…"), action: #selector(LanesWindowController.askCodexToReview(_:)), keyEquivalent: "")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: String(localized: "Close Window"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        main.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = fileMenu

        let editMenu = NSMenu(title: String(localized: "Edit"))
        editMenu.addItem(withTitle: String(localized: "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: String(localized: "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(withTitle: String(localized: "Find…"), action: #selector(NSTextView.performFindPanelAction(_:)), keyEquivalent: "f").tag = Int(NSFindPanelAction.showFindPanel.rawValue)
        main.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = editMenu

        let viewMenu = NSMenu(title: String(localized: "View"))
        let sidebar = viewMenu.addItem(withTitle: String(localized: "Hide Sidebar"), action: #selector(NSSplitViewController.toggleSidebar(_:)), keyEquivalent: "s")
        sidebar.keyEquivalentModifierMask = [.command, .control]
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: String(localized: "Actual Size"), action: #selector(actualSize(_:)), keyEquivalent: "0")
        viewMenu.addItem(withTitle: String(localized: "Bigger"), action: #selector(bigger(_:)), keyEquivalent: "+")
        viewMenu.addItem(withTitle: String(localized: "Smaller"), action: #selector(smaller(_:)), keyEquivalent: "-")
        // ⌘+ needs Shift on many layouts; ⌘= works too, as in most Mac apps.
        let equals = viewMenu.addItem(withTitle: String(localized: "Bigger"), action: #selector(bigger(_:)), keyEquivalent: "=")
        equals.isHidden = true
        equals.allowsKeyEquivalentWhenHidden = true
        viewMenu.addItem(.separator())
        let activity = viewMenu.addItem(withTitle: String(localized: "GitHub Activity"), action: #selector(showGitHubActivity(_:)), keyEquivalent: "a")
        activity.keyEquivalentModifierMask = [.command, .shift]
        activity.target = self
        main.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = viewMenu

        let windowMenu = NSMenu(title: String(localized: "Window"))
        windowMenu.addItem(withTitle: String(localized: "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: String(localized: "Zoom"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        // Browser-style tab shortcuts: ⌘1–⌘8 select that tab, ⌘9 the last one. Hidden to keep the menu short.
        for n in 1...9 {
            let item = windowMenu.addItem(withTitle: n == 9 ? "Select Last Tab" : "Select Tab \(n)",
                                          action: #selector(selectTab(_:)), keyEquivalent: "\(n)")
            item.tag = n
            item.isHidden = true
            item.allowsKeyEquivalentWhenHidden = true
        }
        main.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = windowMenu
        NSApp.windowsMenu = windowMenu

        return main
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    app.run()
}
