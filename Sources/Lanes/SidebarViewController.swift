import AppKit

/// A row of the sidebar: a section heading, or an item to show.
@MainActor
private final class SidebarNode {
    let title: String
    let image: NSImage?
    let item: SidebarItem?
    var children: [SidebarNode]
    let toolTip: String?
    let isPinned: Bool

    init(title: String, symbol: String? = nil, image: NSImage? = nil, item: SidebarItem? = nil, children: [SidebarNode] = [],
         toolTip: String? = nil, isPinned: Bool = false) {
        self.title = title
        self.image = image ?? symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        self.item = item
        self.children = children
        self.toolTip = toolTip
        self.isPinned = isPinned
    }

    /// A section heading, rather than something to show.
    var isSection: Bool { item == nil }
}

private extension NSUserInterfaceItemIdentifier {
    static let heading = Self("heading")
    static let row = Self("row")
}

/// A sidebar row's cell, with a pin at its trailing edge for a pinned repository.
private final class SidebarCell: NSTableCellView {
    let pin = NSImageView()
    /// The text's trailing limit: before the pin when it shows, else the cell's edge, so other rows lose no room to it.
    var beforePin: NSLayoutConstraint?
    var beforeEdge: NSLayoutConstraint?

    var isPinned: Bool {
        get { !pin.isHidden }
        set {
            pin.isHidden = !newValue
            beforeEdge?.isActive = !newValue
            beforePin?.isActive = newValue
        }
    }
}

/// The sidebar: GitHub Activity, then the repositories.
@MainActor
final class SidebarViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    private let outline = NSOutlineView()
    private var sections: [SidebarNode] = []
    /// What's selected, kept here too so the list can be rebuilt without losing it.
    private var selection: SidebarItem?
    /// Set while the selection changes from code, which the window has already acted on.
    private var selectingFromCode = false
    var onSelect: ((SidebarItem?) -> Void)?
    var onOpenInNewTab: ((SidebarItem) -> Void)?

    override func loadView() {
        let column = NSTableColumn(identifier: .row)
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.headerView = nil
        outline.style = .sourceList
        outline.floatsGroupRows = false
        outline.rowSizeStyle = .default
        outline.dataSource = self
        outline.delegate = self
        outline.autosaveExpandedItems = false
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 220, height: 600))
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        view = scroll

        rebuild()
        NotificationCenter.default.addObserver(forName: Repositories.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.repositoriesChanged() }
        }
        NotificationCenter.default.addObserver(forName: Repositories.pinsDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuild() }
        }
    }

    /// Keeps the only column as wide as the sidebar, so names use all of it.
    override func viewDidLayout() {
        super.viewDidLayout()
        outline.sizeLastColumnToFit()
    }

    /// Whether Issues is open to show its repositories, kept across launches (open at first).
    private var issuesExpanded: Bool {
        get { UserDefaults.standard.object(forKey: "sidebarIssuesExpanded") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "sidebarIssuesExpanded") }
    }

    private func rebuild() {
        let paths = Repositories.sorted
        let pinned = Repositories.pinned
        func name(_ path: String) -> String { (path as NSString).lastPathComponent }
        func tip(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }
        let issues = SidebarNode(title: String(localized: "Issues"), symbol: "exclamationmark.circle", item: .issues(nil),
                                 children: paths.map {
                                     SidebarNode(title: name($0), image: Repositories.icon(for: $0), item: .issues($0), toolTip: tip($0),
                                                 isPinned: pinned.contains($0))
                                 })
        sections = [
            SidebarNode(title: String(localized: "GitHub"), children: [
                SidebarNode(title: String(localized: "Activity"), symbol: "chart.bar.xaxis", item: .activity),
                issues,
            ]),
            SidebarNode(title: String(localized: "Repositories"), children: paths.map {
                SidebarNode(title: name($0), image: Repositories.icon(for: $0), item: .repository($0), toolTip: tip($0),
                            isPinned: pinned.contains($0))
            }),
        ]
        selectingFromCode = true
        outline.reloadData()
        for section in sections { outline.expandItem(section) }
        if issuesExpanded { outline.expandItem(issues) }
        selectingFromCode = false
        select(selection)
    }

    private func repositoriesChanged() {
        // A repository removed from the list can't stay selected; its issues give way to all issues.
        guard let path = selection?.repositoryPath, !Repositories.paths.contains(path) else { return rebuild() }
        if case .issues = selection { selection = .issues(nil) } else { selection = nil }
        rebuild()
        onSelect?(selection)
    }

    /// Selects `item` without telling the window, which asked for it.
    func select(_ item: SidebarItem?) {
        selection = item
        _ = view
        selectingFromCode = true
        // One repository's issues are a row inside Issues, which may be collapsed; open it (without
        // remembering that as the user's choice) so the row can be selected.
        // (The outline view knows no parent for a row inside a collapsed one, so look in the model.)
        if let node = node(for: item), let parent = sections.flatMap(\.children).first(where: { $0.children.contains { $0 === node } }) {
            outline.expandItem(parent)
        }
        let row = node(for: item).map { outline.row(forItem: $0) } ?? -1
        if row >= 0 {
            outline.selectRowIndexes([row], byExtendingSelection: false)
            outline.scrollRowToVisible(row)
        } else {
            outline.deselectAll(nil)
        }
        selectingFromCode = false
    }

    private func node(for item: SidebarItem?) -> SidebarNode? {
        guard let item else { return nil }
        let rows = sections.flatMap(\.children)
        return (rows + rows.flatMap(\.children)).first { $0.item == item }
    }

    // MARK: - Outline view

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? SidebarNode)?.children.count ?? sections.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? SidebarNode)?.children[index] ?? sections[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let node = item as? SidebarNode else { return false }
        return node.isSection || !node.children.isEmpty
    }

    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        (item as? SidebarNode)?.isSection ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        !((item as? SidebarNode)?.isSection ?? true)
    }

    func outlineViewItemDidExpand(_ notification: Notification) { rememberIssuesExpansion(notification) }

    func outlineViewItemDidCollapse(_ notification: Notification) { rememberIssuesExpansion(notification) }

    private func rememberIssuesExpansion(_ notification: Notification) {
        guard !selectingFromCode, let node = notification.userInfo?["NSObject"] as? SidebarNode, node.item == .issues(nil) else { return }
        issuesExpanded = outline.isItemExpanded(node)
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? SidebarNode else { return nil }
        let id: NSUserInterfaceItemIdentifier = node.isSection ? .heading : .row
        let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? SidebarCell ?? makeCell(id)
        cell.textField?.stringValue = node.title
        cell.imageView?.image = node.image
        cell.isPinned = node.isPinned
        cell.toolTip = node.toolTip
        return cell
    }

    private func makeCell(_ id: NSUserInterfaceItemIdentifier) -> SidebarCell {
        let cell = SidebarCell()
        cell.identifier = id
        let text = NSTextField(labelWithString: "")
        text.lineBreakMode = .byTruncatingTail
        text.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(text)
        cell.textField = text
        let pin = cell.pin
        pin.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: String(localized: "Pinned"))
        pin.symbolConfiguration = .init(textStyle: .caption1)
        pin.contentTintColor = .tertiaryLabelColor
        pin.isHidden = true
        pin.setContentCompressionResistancePriority(.required, for: .horizontal)
        pin.setContentHuggingPriority(.required, for: .horizontal)
        pin.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(pin)
        cell.beforePin = text.trailingAnchor.constraint(lessThanOrEqualTo: pin.leadingAnchor, constant: -4)
        cell.beforeEdge = text.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4)
        var constraints = [
            pin.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            pin.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            cell.beforeEdge!,
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ]
        if id == .row {
            let image = NSImageView()
            image.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(image)
            cell.imageView = image
            constraints += [
                image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                image.widthAnchor.constraint(equalToConstant: 18),
                text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 6),
            ]
        } else {
            constraints.append(text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2))
        }
        NSLayoutConstraint.activate(constraints)
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !selectingFromCode else { return }
        let item = (outline.item(atRow: outline.selectedRow) as? SidebarNode)?.item
        // Clicking empty space would leave nothing selected; keep showing what was there.
        guard let item else { return select(selection) }
        guard item != selection else { return }
        selection = item
        onSelect?(item)
    }

    // MARK: - Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if let item = (outline.item(atRow: outline.clickedRow) as? SidebarNode)?.item {
            menu.addItem(withTitle: String(localized: "Open in New Tab"), action: #selector(openInNewTab(_:)), keyEquivalent: "")
                .representedObject = item
            if case .repository(let path) = item {
                menu.addItem(withTitle: String(localized: "Show in Finder"), action: #selector(showInFinder(_:)), keyEquivalent: "")
                    .representedObject = path
            }
            if let path = item.repositoryPath {
                let pinned = Repositories.pinned.contains(path)
                menu.addItem(withTitle: pinned ? String(localized: "Unpin") : String(localized: "Pin"),
                             action: #selector(togglePin(_:)), keyEquivalent: "").representedObject = path
            }
            if case .repository(let path) = item {
                menu.addItem(.separator())
                menu.addItem(withTitle: String(localized: "Remove from Sidebar"), action: #selector(remove(_:)), keyEquivalent: "")
                    .representedObject = path
            }
            menu.addItem(.separator())
        }
        // Handled by the app delegate.
        menu.addItem(withTitle: String(localized: "Add Repository…"), action: #selector(NSDocumentController.openDocument(_:)), keyEquivalent: "")
        for item in menu.items where item.action != #selector(NSDocumentController.openDocument(_:)) { item.target = self }
    }

    @objc private func openInNewTab(_ sender: NSMenuItem) {
        if let item = sender.representedObject as? SidebarItem { onOpenInNewTab?(item) }
    }

    @objc private func showInFinder(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    @objc private func togglePin(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        Repositories.setPinned(path, !Repositories.pinned.contains(path))
    }

    @objc private func remove(_ sender: NSMenuItem) {
        if let path = sender.representedObject as? String { Repositories.remove(path) }
    }
}
