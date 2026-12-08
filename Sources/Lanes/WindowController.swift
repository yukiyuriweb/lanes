import AppKit

/// What a window shows, picked in its sidebar.
enum SidebarItem: Hashable {
    case activity
    /// The open issues of one repository (its top-level directory's path), or of all of them.
    case issues(String?)
    case repository(String)   // the top-level directory's path

    /// How a window's tabs are saved. Paths start with "/", so they can't be taken for "activity" or "issues".
    var saved: String {
        switch self {
        case .activity: return "activity"
        case .issues(let path): return path.map { "issues:" + $0 } ?? "issues"
        case .repository(let path): return path
        }
    }

    init?(saved: String) {
        switch saved {
        case "activity": self = .activity
        case "issues": self = .issues(nil)
        case _ where saved.hasPrefix("issues:/"): self = .issues(String(saved.dropFirst("issues:".count)))
        case _ where saved.hasPrefix("/"): self = .repository(saved)
        default: return nil
        }
    }

    /// The repository it's about, if any.
    var repositoryPath: String? {
        switch self {
        case .activity, .issues(nil): return nil
        case .issues(let path?), .repository(let path): return path
        }
    }
}

/// The repositories listed in every window's sidebar, kept across launches.
@MainActor
enum Repositories {
    static let didChange = Notification.Name("LanesRepositoriesDidChange")
    /// Posted when only the pins change, which reorders the sidebar but leaves the repositories as they were.
    static let pinsDidChange = Notification.Name("LanesRepositoryPinsDidChange")
    private static let key = "repositories"

    /// Whether the list has been saved before (earlier versions only saved the open tabs).
    static var isSaved: Bool { UserDefaults.standard.object(forKey: key) != nil }

    static var paths: [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }

    /// The paths in the order the sidebar lists them: pinned ones first, then by name, then by path.
    static var sorted: [String] {
        let pinned = self.pinned
        return paths.sorted {
            let (pa, pb) = (pinned.contains($0), pinned.contains($1))
            if pa != pb { return pa }
            let (a, b) = (($0 as NSString).lastPathComponent, ($1 as NSString).lastPathComponent)
            return a == b ? $0 < $1 : a.localizedStandardCompare(b) == .orderedAscending
        }
    }

    // MARK: Pins

    private static let pinKey = "pinnedRepositories"

    /// The repositories listed before the others.
    static var pinned: Set<String> { Set(UserDefaults.standard.stringArray(forKey: pinKey) ?? []) }

    static func setPinned(_ path: String, _ pin: Bool) {
        var all = pinned
        if pin { all.insert(path) } else { all.remove(path) }
        UserDefaults.standard.set(all.sorted(), forKey: pinKey)
        NotificationCenter.default.post(name: pinsDidChange, object: nil)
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
        UserDefaults.standard.set(pinned.subtracting([path]).sorted(), forKey: pinKey)
        var colors = savedColors
        colors[path] = nil
        UserDefaults.standard.set(colors, forKey: colorKey)
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    // MARK: Colors

    /// Colors that read well with white text on them, in light and dark mode.
    private static let palette: [NSColor] = [.systemBlue, .systemOrange, .systemGreen, .systemPurple, .systemPink, .systemTeal,
                                             .systemIndigo, .systemRed, .systemBrown, .systemCyan, .systemMint]
    private static let colorKey = "repositoryColors"
    private static var savedColors: [String: Int] { UserDefaults.standard.dictionary(forKey: colorKey) as? [String: Int] ?? [:] }

    /// The repository's color: picked once, the one fewest other repositories have, and kept from then on, so a
    /// repository keeps its color as others come and go.
    static func color(for path: String) -> NSColor {
        var colors = savedColors
        if let index = colors[path], palette.indices.contains(index) { return palette[index] }
        let inUse = paths.compactMap { colors[$0] }
        let index = palette.indices.min { a, b in inUse.filter { $0 == a }.count < inUse.filter { $0 == b }.count }!
        colors[path] = index
        UserDefaults.standard.set(colors, forKey: colorKey)
        return palette[index]
    }

    /// A rounded square in the repository's color with its initial, like an app's icon for it.
    static func icon(for path: String, size: CGFloat = 18) -> NSImage {
        let color = color(for: path)
        let initial = String((path as NSString).lastPathComponent.first.map(Character.init) ?? "?").uppercased()
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let shape = NSBezierPath(roundedRect: rect, xRadius: size * 0.27, yRadius: size * 0.27)
            NSGradient(starting: color.blended(withFraction: 0.25, of: .white) ?? color, ending: color)?.draw(in: shape, angle: -90)
            let font = NSFont.systemFont(ofSize: size * 0.58, weight: .bold)
            let text = NSAttributedString(string: initial, attributes: [.font: font, .foregroundColor: NSColor.white])
            let bounds = text.size()
            text.draw(at: NSPoint(x: rect.midX - bounds.width / 2, y: rect.midY - bounds.height / 2))
            return true
        }
        image.accessibilityDescription = (path as NSString).lastPathComponent
        return image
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
        split.addSplitViewItem(contentItem)
        split.splitView.autosaveName = "Sidebar"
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

    /// Every scope of Issues shares one view, so the issues load once per window.
    private func key(_ item: SidebarItem) -> SidebarItem {
        if case .issues = item { return .issues(nil) }
        return item
    }

    private func content(for item: SidebarItem) -> ContentController {
        if let existing = contents[key(item)] { return existing }
        let made: ContentController
        switch item {
        case .activity: made = ActivityViewController()
        case .issues: made = IssuesViewController()
        case .repository(let path): made = RepositoryViewController(repository: URL(fileURLWithPath: path))
        }
        made.loadingDidChange = { [weak self, weak made] in
            guard let self, let made, self.current === made else { return }
            self.updateSpinner()
        }
        contents[key(item)] = made
        return made
    }

    private func show(_ item: SidebarItem?) {
        // A repository removed from the sidebar is forgotten; showing it again starts over.
        let listed = Set(Repositories.paths)
        contents = contents.filter { if case .repository(let path) = $0.key { return listed.contains(path) } else { return true } }
        selection = item
        let shown = item.map(content(for:))
        if case .issues(let path) = item { (shown as? IssuesViewController)?.repositoryPath = path }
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
        case .issues(let path):
            window?.title = String(localized: "Issues")
            window?.subtitle = path.map { ($0 as NSString).lastPathComponent } ?? ""
            window?.representedURL = nil
        case nil:
            window?.title = "Lanes"
            window?.subtitle = ""
            window?.representedURL = nil
        }
        updateToolbar()
        updateSpinner()
    }

    private var current: ContentController? { selection.flatMap { contents[key($0)] } }

    private func updateSpinner() {
        if current?.isLoading == true { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }

    // MARK: - Commands

    @objc func reload(_ sender: Any?) { current?.reload() }

    @objc func askGeminiToReview(_ sender: Any?) {
        (current as? RepositoryViewController)?.askGeminiToReview(sender)
    }

    @objc func askCodexToReview(_ sender: Any?) {
        (current as? RepositoryViewController)?.askCodexToReview(sender)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(reload(_:)): return current != nil
        case #selector(askGeminiToReview(_:)), #selector(askCodexToReview(_:)): return (current as? RepositoryViewController)?.validateMenuItem(menuItem) ?? false
        default: return true
        }
    }

    // MARK: - Toolbar

    /// The selected item's own toolbar items go between the content's flexible space and the loading indicator.
    private func updateToolbar() {
        guard let toolbar = window?.toolbar else { return }
        let ids = toolbar.items.map(\.itemIdentifier)
        guard let separator = ids.firstIndex(of: .sidebarTrackingSeparator),
              let start = ids[separator...].firstIndex(of: .flexibleSpace), let end = ids.firstIndex(of: .loading) else { return }
        let wanted = current?.toolbarItemIdentifiers ?? []
        guard Array(ids[(start + 1)..<end]) != wanted else { return }
        for i in stride(from: end - 1, to: start, by: -1) { toolbar.removeItem(at: i) }
        for (n, id) in wanted.enumerated() { toolbar.insertItem(withItemIdentifier: id, at: start + 1 + n) }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        // The sidebar button sits at the sidebar's trailing edge, as in SwiftUI's NavigationSplitView.
        [.flexibleSpace, .toggleSidebar, .sidebarTrackingSeparator, .flexibleSpace]
            + (current?.toolbarItemIdentifiers ?? []) + [.loading, .reload]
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

/// Holds the selected item's view. Views that start with a scroll view go under the toolbar, which they
/// make room for themselves; the others are placed below it.
@MainActor
private final class ContentContainerViewController: NSViewController {
    private var shown: NSViewController?

    override func loadView() { view = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 700)) }

    func show(_ controller: NSViewController, extendsUnderToolbar: Bool) {
        guard controller !== shown else { return }
        if let shown {
            shown.view.removeFromSuperview()
            shown.removeFromParent()
        }
        shown = controller
        addChild(controller)
        let child = controller.view
        child.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(child)
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            child.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            child.topAnchor.constraint(equalTo: extendsUnderToolbar ? view.topAnchor : view.safeAreaLayoutGuide.topAnchor),
        ])
    }
}

/// Shown when nothing is selected in the sidebar.
@MainActor
private final class PlaceholderViewController: NSViewController {
    override func loadView() {
        view = EmptyStateView(symbol: "sidebar.left", title: String(localized: "No Selection"),
                              message: String(localized: "Choose an item in the sidebar."))
    }
}

/// A centered symbol, title and message, for a view with nothing to show (like SwiftUI's ContentUnavailableView).
@MainActor
final class EmptyStateView: NSView {
    private let title = NSTextField(labelWithString: "")
    private let message = NSTextField(wrappingLabelWithString: "")
    private let image = NSImageView()

    init(symbol: String, title: String, message: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        image.symbolConfiguration = .init(pointSize: 40, weight: .regular)
        image.contentTintColor = .tertiaryLabelColor
        self.title.font = .preferredFont(forTextStyle: .title2)
        self.title.alignment = .center
        self.message.font = .preferredFont(forTextStyle: .body)
        self.message.textColor = .secondaryLabelColor
        self.message.alignment = .center
        self.message.isSelectable = false
        let stack = NSStackView(views: [image, self.title, self.message])
        stack.orientation = .vertical
        stack.spacing = 8
        stack.setCustomSpacing(14, after: image)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40),
            self.message.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
        ])
        set(symbol: symbol, title: title, message: message)
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(symbol: String, title: String, message: String) {
        image.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        self.title.stringValue = title
        self.message.stringValue = message
        self.message.isHidden = message.isEmpty
    }
}
