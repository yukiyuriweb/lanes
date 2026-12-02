import AppKit

/// A row of the sidebar: a section heading, or an item to show.
@MainActor
private final class SidebarNode {
    let title: String
    let symbol: String?
    let item: SidebarItem?
    var children: [SidebarNode]
    let toolTip: String?

    init(title: String, symbol: String? = nil, item: SidebarItem? = nil, children: [SidebarNode] = [], toolTip: String? = nil) {
        self.title = title
        self.symbol = symbol
        self.item = item
        self.children = children
        self.toolTip = toolTip
    }
}

private extension NSUserInterfaceItemIdentifier {
    static let heading = Self("heading")
    static let row = Self("row")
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
    }

    private func rebuild() {
        let repositories = Repositories.sorted.map { path in
            SidebarNode(title: (path as NSString).lastPathComponent, symbol: "arrow.triangle.branch",
                        item: .repository(path), toolTip: (path as NSString).abbreviatingWithTildeInPath)
        }
        sections = [
            SidebarNode(title: String(localized: "GitHub"), children: [
                SidebarNode(title: String(localized: "Activity"), symbol: "chart.bar.xaxis", item: .activity),
                SidebarNode(title: String(localized: "Issues"), symbol: "exclamationmark.circle", item: .issues),
            ]),
            SidebarNode(title: String(localized: "Repositories"), children: repositories),
        ]
        selectingFromCode = true
        outline.reloadData()
        for section in sections { outline.expandItem(section) }
        selectingFromCode = false
        select(selection)
    }

    private func repositoriesChanged() {
        // A repository removed from the list can't stay selected.
        if case .repository(let path) = selection, !Repositories.paths.contains(path) {
            selection = nil
            rebuild()
            onSelect?(nil)
        } else {
            rebuild()
        }
    }

    /// Selects `item` without telling the window, which asked for it.
    func select(_ item: SidebarItem?) {
        selection = item
        _ = view
        let row = node(for: item).map { outline.row(forItem: $0) } ?? -1
        selectingFromCode = true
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
        return sections.flatMap(\.children).first { $0.item == item }
    }

    // MARK: - Outline view

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? SidebarNode)?.children.count ?? sections.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? SidebarNode)?.children[index] ?? sections[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? SidebarNode)?.item == nil
    }

    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        (item as? SidebarNode)?.item == nil
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        (item as? SidebarNode)?.item != nil
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? SidebarNode else { return nil }
        let id: NSUserInterfaceItemIdentifier = node.item == nil ? .heading : .row
        let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? makeCell(id)
        cell.textField?.stringValue = node.title
        cell.imageView?.image = node.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        cell.toolTip = node.toolTip
        return cell
    }

    private func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = id
        let text = NSTextField(labelWithString: "")
        text.lineBreakMode = .byTruncatingTail
        text.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(text)
        cell.textField = text
        var constraints = [
            text.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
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

    @objc private func remove(_ sender: NSMenuItem) {
        if let path = sender.representedObject as? String { Repositories.remove(path) }
    }
}
