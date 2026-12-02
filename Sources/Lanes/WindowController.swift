import AppKit

/// What a window shows, picked in its sidebar.
enum SidebarItem: Hashable {
    case activity
    case repository(String)   // the top-level directory's path

    /// How a window's tabs are saved. Paths start with "/", so they can't be taken for "activity".
    var saved: String {
        switch self {
        case .activity: return "activity"
        case .repository(let path): return path
        }
    }

    init?(saved: String) {
        if saved == "activity" { self = .activity } else if saved.hasPrefix("/") { self = .repository(saved) } else { return nil }
    }
}

/// The repositories listed in every window's sidebar, kept across launches.
@MainActor
enum Repositories {
    static let didChange = Notification.Name("LanesRepositoriesDidChange")
    private static let key = "repositories"

    /// Whether the list has been saved before (earlier versions only saved the open tabs).
    static var isSaved: Bool { UserDefaults.standard.object(forKey: key) != nil }

    static var paths: [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }

    /// The paths in the order the sidebar lists them: by name, then by path.
    static var sorted: [String] {
        paths.sorted {
            let (a, b) = (($0 as NSString).lastPathComponent, ($1 as NSString).lastPathComponent)
            return a == b ? $0 < $1 : a.localizedStandardCompare(b) == .orderedAscending
        }
    }

    static func add(_ new: [String]) {
        var all = paths
        for path in new where !all.contains(path) { all.append(path) }
        guard all.count > paths.count || !isSaved else { return }
        UserDefaults.standard.set(all, forKey: key)
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    static func remove(_ path: String) {
        UserDefaults.standard.set(paths.filter { $0 != path }, forKey: key)
        NotificationCenter.default.post(name: didChange, object: nil)
    }
}

/// A view controller the window can show next to the sidebar.
@MainActor
protocol ContentController: NSViewController {
    func reload()
    var isLoading: Bool { get }
    /// Set by the window, to show or hide its loading indicator.
    var loadingDidChange: (() -> Void)? { get set }
    /// Toolbar items of its own, shown before Reload while it's selected.
    var toolbarItemIdentifiers: [NSToolbarItem.Identifier] { get }
    func makeToolbarItem(_ identifier: NSToolbarItem.Identifier) -> NSToolbarItem?
}

extension ContentController {
    var toolbarItemIdentifiers: [NSToolbarItem.Identifier] { [] }
    func makeToolbarItem(_ identifier: NSToolbarItem.Identifier) -> NSToolbarItem? { nil }
}

private extension NSToolbarItem.Identifier {
    static let loading = Self("loading")
    static let reload = Self("reload")
}

/// A window (or tab): the sidebar, and the selected item's view next to it.
@MainActor
final class LanesWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSMenuItemValidation {
    private let split = NSSplitViewController()
    private let sidebar = SidebarViewController()
    private let container = ContentContainerViewController()
    private let spinner = NSProgressIndicator()
    /// The views of the items shown so far, so going back to one keeps where it was.
    private var contents: [SidebarItem: ContentController] = [:]
    private var sidebarCollapse: NSKeyValueObservation?
    private(set) var selection: SidebarItem?
    var onClose: (() -> Void)?
    /// Called when the user picks another item, so the app can save it.
    var onSelectionChange: (() -> Void)?
    /// Opens an item in a new tab of this window (from the sidebar's menu).
    var onOpenInNewTab: ((SidebarItem) -> Void)?

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "Lanes"
        // The controller owns the window; AppKit releasing it on close as well would over-release it.
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .unified
        window.contentMinSize = NSSize(width: 640, height: 440)
        super.init(window: window)

        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = 180
        sidebarItem.maximumThickness = 400
        split.addSplitViewItem(sidebarItem)
        let contentItem = NSSplitViewItem(viewController: container)
        contentItem.minimumThickness = 460
        // Lets the sidebar float over the content as a glass pane, as in macOS 26's own apps, instead of
        // sitting beside it; the content keeps clear of it through its safe area.
        contentItem.automaticallyAdjustsSafeAreaInsets = true
        split.addSplitViewItem(contentItem)
        split.splitView.autosaveName = "Sidebar"
        // The content's safe area follows the sidebar, but changing it doesn't lay the content out again.
        NotificationCenter.default.addObserver(forName: NSSplitView.didResizeSubviewsNotification, object: split.splitView,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.container.placeContent() }
        }
        sidebarCollapse = sidebarItem.observe(\.isCollapsed) { [weak self] _, _ in
            DispatchQueue.main.async { self?.container.placeContent() }
        }
        window.contentViewController = split
        window.setContentSize(NSSize(width: 1200, height: 800))

        sidebar.onSelect = { [weak self] item in
            self?.show(item)
            self?.onSelectionChange?()
        }
        sidebar.onOpenInNewTab = { [weak self] in self?.onOpenInNewTab?($0) }

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.toolTip = String(localized: "Loading…")
        // Each window gets its own identifier: toolbars that share one mirror each other's items.
        let toolbar = NSToolbar(identifier: "Lanes-\(UUID().uuidString)")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar

        show(nil)
        window.center()
        // Only one window can own the autosave name; later ones are placed by the app delegate.
        window.setFrameAutosaveName("MainWindow")
        window.tabbingIdentifier = "Lanes"
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError() }

    func windowWillClose(_ notification: Notification) { onClose?() }

    /// Selects `item` in the sidebar and shows it.
    func select(_ item: SidebarItem?) {
        sidebar.select(item)
        show(item)
    }

    /// The repository's view, made if this window hasn't shown it yet.
    func repository(_ path: String) -> RepositoryViewController? {
        content(for: .repository(path)) as? RepositoryViewController
    }

    private func content(for item: SidebarItem) -> ContentController {
        if let existing = contents[item] { return existing }
        let made: ContentController
        switch item {
        case .activity: made = ActivityViewController()
        case .repository(let path): made = RepositoryViewController(repository: URL(fileURLWithPath: path))
        }
        made.loadingDidChange = { [weak self, weak made] in
            guard let self, let made, self.selection.flatMap({ self.contents[$0] }) === made else { return }
            self.updateSpinner()
        }
        contents[item] = made
        return made
    }

    private func show(_ item: SidebarItem?) {
        // A repository removed from the sidebar is forgotten; showing it again starts over.
        let listed = Set(Repositories.paths)
        contents = contents.filter { if case .repository(let path) = $0.key { return listed.contains(path) } else { return true } }
        selection = item
        let shown = item.map(content(for:))
        container.show(shown ?? PlaceholderViewController(), extendsUnderToolbar: shown is RepositoryViewController)
        switch item {
        case .repository(let path):
            let url = URL(fileURLWithPath: path)
            window?.title = url.lastPathComponent
            window?.subtitle = path
            // Lets other apps (such as time trackers) read the repository through the Accessibility API.
            window?.representedURL = url
        case .activity:
            window?.title = String(localized: "GitHub Activity")
            window?.subtitle = ""
            window?.representedURL = nil
        case nil:
            window?.title = "Lanes"
            window?.subtitle = ""
            window?.representedURL = nil
        }
        updateToolbar()
        updateSpinner()
    }

    private var current: ContentController? { selection.flatMap { contents[$0] } }

    private func updateSpinner() {
        if current?.isLoading == true { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }

    // MARK: - Commands

    @objc func reload(_ sender: Any?) { current?.reload() }

    @objc func askCodexToReview(_ sender: Any?) {
        (current as? RepositoryViewController)?.askCodexToReview(sender)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(reload(_:)): return current != nil
        case #selector(askCodexToReview(_:)): return (current as? RepositoryViewController)?.validateMenuItem(menuItem) ?? false
        default: return true
        }
    }

    // MARK: - Toolbar

    /// The selected item's own toolbar items go between the flexible space and the loading indicator.
    private func updateToolbar() {
        guard let toolbar = window?.toolbar else { return }
        let ids = toolbar.items.map(\.itemIdentifier)
        guard let start = ids.firstIndex(of: .flexibleSpace), let end = ids.firstIndex(of: .loading) else { return }
        let wanted = current?.toolbarItemIdentifiers ?? []
        guard Array(ids[(start + 1)..<end]) != wanted else { return }
        for i in stride(from: end - 1, to: start, by: -1) { toolbar.removeItem(at: i) }
        for (n, id) in wanted.enumerated() { toolbar.insertItem(withItemIdentifier: id, at: start + 1 + n) }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, .flexibleSpace] + (current?.toolbarItemIdentifiers ?? []) + [.loading, .reload]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, .flexibleSpace, .activityDays, .loading, .reload]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch id {
        case .loading:
            let item = NSToolbarItem(itemIdentifier: id)
            item.view = spinner
            item.label = String(localized: "Loading…")
            item.isBordered = false
            return item
        case .reload:
            let item = NSToolbarItem(itemIdentifier: id)
            item.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: String(localized: "Reload"))
            item.label = String(localized: "Reload")
            item.toolTip = String(localized: "Reload") + " (⌘R)"
            item.isBordered = true
            item.target = self
            item.action = #selector(reload(_:))
            return item
        default:
            return current?.makeToolbarItem(id)
        }
    }
}

/// Holds the selected item's view, clear of the sidebar floating over its leading edge. Views that start
/// with a scroll view go under the toolbar, which they make room for themselves; the others are placed below it.
/// The view is placed by frame rather than constraints: tying it to the safe area, which follows the window's
/// width, would let the constraints grow the window without end.
@MainActor
private final class ContentContainerViewController: NSViewController {
    private var shown: NSViewController?
    private var extendsUnderToolbar = false

    override func loadView() { view = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 700)) }

    func show(_ controller: NSViewController, extendsUnderToolbar: Bool) {
        guard controller !== shown else { return }
        if let shown {
            shown.view.removeFromSuperview()
            shown.removeFromParent()
        }
        shown = controller
        self.extendsUnderToolbar = extendsUnderToolbar
        addChild(controller)
        controller.view.translatesAutoresizingMaskIntoConstraints = true
        view.addSubview(controller.view)
        placeContent()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        placeContent()
    }

    func placeContent() {
        guard let child = shown?.view else { return }
        let insets = view.safeAreaInsets
        var frame = view.bounds
        frame.origin.x += insets.left
        frame.size.width = max(frame.width - insets.left - insets.right, 0)
        if !extendsUnderToolbar {
            // Not flipped: the toolbar is at the top, at the high y values.
            frame.size.height = max(frame.height - insets.top, 0)
        }
        if child.frame != frame { child.frame = frame }
    }
}

/// Shown when nothing is selected in the sidebar.
@MainActor
private final class PlaceholderViewController: NSViewController {
    override func loadView() {
        let image = NSImageView(image: NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: nil)!)
        image.symbolConfiguration = .init(pointSize: 40, weight: .regular)
        image.contentTintColor = .tertiaryLabelColor
        let title = NSTextField(labelWithString: String(localized: "No Selection"))
        title.font = .preferredFont(forTextStyle: .title2)
        let message = NSTextField(labelWithString: String(localized: "Choose a repository or GitHub Activity in the sidebar."))
        message.font = .preferredFont(forTextStyle: .body)
        message.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [image, title, message])
        stack.orientation = .vertical
        stack.spacing = 8
        stack.setCustomSpacing(14, after: image)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: root.centerYAnchor),
        ])
        view = root
    }
}
