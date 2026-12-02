import AppKit

private extension NSUserInterfaceItemIdentifier {
    static let issue = Self("issue")
}

/// Open issues of every repository in the sidebar: a list, most recently updated first, and the selected issue.
@MainActor
final class IssuesViewController: NSViewController, ContentController, NSTableViewDataSource, NSTableViewDelegate,
                                  NSMenuDelegate {
    private let table = NSTableView()
    private let textView: NSTextView
    private let textScroll = NSScrollView()
    private let notice = NSTextField(wrappingLabelWithString: "")
    private let empty = EmptyStateView(symbol: "exclamationmark.circle", title: "", message: "")
    private let split = NSSplitView()
    /// Every issue loaded, and those of `repositoryPath`, in list order.
    private var issues: [Issue] = []
    private var shown: [Issue] = []
    /// The repositories (top-level paths in the sidebar) each issue came from, by its URL, in sidebar order:
    /// clones of one GitHub repository share its issues.
    private var sources: [String: [String]] = [:]
    /// The repository whose issues are listed, or nil for all of them; set from the sidebar.
    var repositoryPath: String? {
        didSet { if oldValue != repositoryPath && isViewLoaded { render() } }
    }
    private var viewer = ""
    /// The repositories whose issues couldn't be loaded.
    private var failed: [String] = []
    /// Issues left out because a repository has more than the query fetches, by repository.
    private var hidden: [String: Int] = [:]
    /// Bumped on each load, so an older load can't overwrite a newer one.
    private var issueToken = 0
    private var loading = false { didSet { loadingDidChange?() } }
    private var loaded = false
    /// Set when the sidebar's repositories change while the list isn't on screen.
    private var stale = false
    /// Set while `render` reloads the list and selects the same issue again.
    private var reselecting = false
    private let proseWidth: CGFloat = 760
    var loadingDidChange: (() -> Void)?

    var isLoading: Bool { loading }

    private let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy/MM/dd HH:mm"
        return f
    }()

    init() {
        // TextKit 1: the text uses text tables and blocks, which TextKit 2 can't lay out.
        textView = NSTextView(usingTextLayoutManager: false)
        textView.textContainer?.replaceLayoutManager(PillLayoutManager())
        super.init(nibName: nil, bundle: nil)
        NotificationCenter.default.addObserver(forName: Repositories.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.loaded else { return }
                if self.view.window != nil { self.reload() } else { self.stale = true }
            }
        }
        NotificationCenter.default.addObserver(forName: TextSize.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTextSize() }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let column = NSTableColumn(identifier: .issue)
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .inset
        table.rowHeight = TextSize.pt(46)
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openOnGitHub(_:))
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        let tableScroll = NSScrollView()
        tableScroll.documentView = table
        tableScroll.hasVerticalScroller = true

        notice.font = .preferredFont(forTextStyle: .footnote)
        notice.textColor = .secondaryLabelColor
        notice.isSelectable = false
        let list = NSStackView(views: [tableScroll, notice])
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 6
        list.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 8, right: 0)
        tableScroll.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        notice.leadingAnchor.constraint(equalTo: list.leadingAnchor, constant: 14).isActive = true
        notice.trailingAnchor.constraint(equalTo: list.trailingAnchor, constant: -14).isActive = true

        textView.isEditable = false
        textView.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        textView.textContainerInset = NSSize(width: 24, height: 20)
        textView.autoresizingMask = [.width]
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = false
        textScroll.documentView = textView
        textScroll.hasVerticalScroller = true
        textScroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: textScroll.contentView,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.fitProseWidth() }
        }

        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(list)
        split.addArrangedSubview(textScroll)
        split.autosaveName = "IssuesSplit"
        split.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)

        let root = NSView(frame: split.frame)
        split.autoresizingMask = [.width, .height]
        root.addSubview(split)
        empty.frame = root.bounds
        empty.autoresizingMask = [.width, .height]
        root.addSubview(empty)
        view = root
        render()
    }

    /// Without a saved divider position, the list starts out at a width that suits it.
    private var placedDivider = UserDefaults.standard.object(forKey: "NSSplitView Subview Frames IssuesSplit") != nil

    override func viewDidLayout() {
        super.viewDidLayout()
        guard !placedDivider, split.bounds.width > 0 else { return }
        placedDivider = true
        split.setPosition(380, ofDividerAt: 0)
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        if !loaded || stale {
            loaded = true
            reload()
        }
    }

    // MARK: - Loading

    func reload() {
        stale = false
        issueToken += 1
        let token = issueToken
        let repos = Repositories.paths.map { URL(fileURLWithPath: $0) }
        loading = true
        render(redrawingDetail: false)   // the data hasn't changed yet
        Task.detached {
            if let first = repos.first { Emoji.load(in: first) }   // so the first rendering shows :+1: as 👍
            // Each repository on its own, all at once; one that fails doesn't hold up or hide the others.
            let results = await withTaskGroup(of: (URL, (issues: PullRequest.Nodes<Issue>, viewer: String)?).self) { group in
                for repo in repos { group.addTask { (repo, GitHub.issues(in: repo)) } }
                var results: [(URL, (issues: PullRequest.Nodes<Issue>, viewer: String)?)] = []
                for await result in group { results.append(result) }
                return results
            }
            await MainActor.run {
                guard token == self.issueToken else { return }
                self.loading = false
                self.apply(results)
            }
        }
    }

    private func apply(_ results: [(URL, (issues: PullRequest.Nodes<Issue>, viewer: String)?)]) {
        var byURL: [String: Issue] = [:]
        sources = [:]
        failed = []
        hidden = [:]
        // In sidebar order, so an issue shared by clones takes the color of the first.
        let order = Repositories.sorted
        for (repo, result) in results.sorted(by: { (order.firstIndex(of: $0.0.path) ?? .max) < (order.firstIndex(of: $1.0.path) ?? .max) }) {
            guard let result else {
                failed.append(repo.path)
                continue
            }
            if !result.viewer.isEmpty { viewer = result.viewer }
            // Two clones of one GitHub repository list its issues once.
            for issue in result.issues.nodes {
                byURL[issue.url] = issue
                sources[issue.url, default: []].append(repo.path)
            }
            if result.issues.hidden > 0 { hidden[repo.path] = result.issues.hidden }
        }
        issues = byURL.values.sorted { $0.updatedAt > $1.updatedAt }
        render()
    }

    /// Lists the issues of `repositoryPath` (or all of them), keeping the selected one selected (and drawing it again with
    /// its new data, unless `redrawingDetail` is false).
    private func render(redrawingDetail: Bool = true) {
        let selected = table.selectedRow >= 0 && table.selectedRow < shown.count ? shown[table.selectedRow].url : nil
        shown = repositoryPath.map { path in issues.filter { sources[$0.url]?.contains(path) ?? false } } ?? issues
        // Reloading and reselecting notify the delegate; the issue is drawn here instead, at most once.
        reselecting = true
        table.reloadData()
        if let selected, let row = shown.firstIndex(where: { $0.url == selected }) {
            table.selectRowIndexes([row], byExtendingSelection: false)
            if redrawingDetail { showIssue(shown[row]) }
        } else {
            table.deselectAll(nil)
            clearText()
        }
        reselecting = false

        func name(_ path: String) -> String { (path as NSString).lastPathComponent }
        let relevant = { (path: String) in self.repositoryPath == nil || self.repositoryPath == path }
        let failedHere = failed.filter(relevant)
        var lines: [String] = []
        if !failedHere.isEmpty {
            let names = failedHere.map(name).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            lines.append(String(localized: "Couldn’t load: \(names.joined(separator: ", "))"))
        }
        for (path, count) in hidden.sorted(by: { name($0.key) < name($1.key) }) where relevant(path) {
            lines.append(String(localized: "\(count) older issues of \(name(path)) are only on GitHub"))
        }
        notice.stringValue = lines.joined(separator: "\n")
        notice.isHidden = lines.isEmpty

        // With nothing to list, say why instead.
        let state: (String, String, String)?
        if !shown.isEmpty {
            state = nil
        } else if Repositories.paths.isEmpty {
            state = ("folder.badge.plus", String(localized: "No Repositories"),
                     String(localized: "Add a repository to the sidebar to see its issues."))
        } else if loading {
            state = ("exclamationmark.circle", String(localized: "Loading…"), "")
        } else if GitHub.cliPath == nil {
            state = ("exclamationmark.triangle", String(localized: "GitHub CLI is required"),
                     String(localized: "Install GitHub CLI, then run gh auth login --hostname github.com in Terminal and reload."))
        } else if repositoryPath != nil ? !failedHere.isEmpty : failed.count == Repositories.paths.count {
            state = ("exclamationmark.triangle", String(localized: "Couldn’t load issues"),
                     String(localized: "Check that gh is signed in and that the repositories are on GitHub, then reload."))
        } else {
            state = ("checkmark.circle", String(localized: "No Open Issues"), notice.stringValue)
        }
        if let state { empty.set(symbol: state.0, title: state.1, message: state.2) }
        empty.isHidden = state == nil
        split.isHidden = state != nil
    }

    // MARK: - Detail

    private func showIssue(_ issue: Issue) {
        if SeenIssues.isUnread(issue, viewer: viewer) {
            SeenIssues.markSeen(issue, viewer: viewer)
            if let row = shown.firstIndex(where: { $0.url == issue.url }) { table.reloadData(forRowIndexes: [row], columnIndexes: [0]) }
        }
        let sameIssue = textView.textStorage?.length ?? 0 > 0 && shownURL == issue.url
        let origin = textScroll.contentView.bounds.origin
        shownURL = issue.url
        textView.frame.size.width = textScroll.contentSize.width
        fitProseWidth()
        textView.textStorage?.setAttributedString(renderIssue(issue, dateFormatter: dateFormatter))
        if sameIssue, let container = textView.textContainer {
            // A reload or a new text size keeps the scroll position.
            textView.layoutManager?.ensureLayout(for: container)
            textView.scroll(origin)
        } else {
            textView.scroll(.zero)
        }
    }

    private var shownURL: String?

    private func clearText() {
        shownURL = nil
        textView.string = ""
    }

    /// Prose wraps to the pane's width, up to `proseWidth` so lines stay easy to read.
    private func fitProseWidth() {
        let available = textScroll.contentSize.width - 2 * textView.textContainerInset.width
        textView.textContainer?.containerSize = NSSize(width: max(min(available, TextSize.pane(proseWidth)), 100),
                                                       height: CGFloat.greatestFiniteMagnitude)
    }

    private func applyTextSize() {
        guard isViewLoaded else { return }
        table.rowHeight = TextSize.pt(46)
        table.reloadData()
        render()
    }

    // MARK: - Commands

    private func issue(at row: Int) -> Issue? { row >= 0 && row < shown.count ? shown[row] : nil }

    /// The clicked row for the context menu, or else the selected one.
    private var targetIssue: Issue? { issue(at: table.clickedRow) ?? issue(at: table.selectedRow) }

    @objc private func openOnGitHub(_ sender: Any?) {
        if let issue = targetIssue, let url = URL(string: issue.url) { NSWorkspace.shared.open(url) }
    }

    /// ⌘C in the list copies the issue's link.
    @objc func copy(_ sender: Any?) {
        guard let issue = issue(at: table.selectedRow) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(issue.url, forType: .string)
    }

    @objc private func copyLink(_ sender: Any?) {
        guard let issue = targetIssue else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(issue.url, forType: .string)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if table.clickedRow >= 0 {
            menu.addItem(withTitle: String(localized: "Open on GitHub"), action: #selector(openOnGitHub(_:)), keyEquivalent: "").target = self
            menu.addItem(withTitle: String(localized: "Copy Link"), action: #selector(copyLink(_:)), keyEquivalent: "").target = self
        }
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: .issue, owner: nil) as? IssueCellView ?? {
            let c = IssueCellView()
            c.identifier = .issue
            return c
        }()
        let issue = shown[row]
        // Listing one repository's issues, its badge on every row would say nothing.
        let badge = repositoryPath == nil ? sources[issue.url]?.first.map(Repositories.color(for:)) : nil
        cell.set(issue, unread: SeenIssues.isUnread(issue, viewer: viewer), badge: badge)
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !reselecting else { return }
        if let issue = issue(at: table.selectedRow) { showIssue(issue) } else { clearText() }
    }
}

/// An issue's row, laid out like a message in Mail: a blue dot if unread, the title with a short date at the
/// top right, and the repository (as a badge in its color), number and labels below.
@MainActor
private final class IssueCellView: NSTableCellView {
    private let dot = NSTextField(labelWithString: "●")
    private let title = NSTextField(labelWithString: "")
    private let date = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        dot.textColor = .systemBlue
        date.textColor = .secondaryLabelColor
        detail.textColor = .secondaryLabelColor
        title.lineBreakMode = .byTruncatingTail
        detail.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        date.setContentCompressionResistancePriority(.required, for: .horizontal)
        for v in [dot, title, date, detail] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        let dotWidth: CGFloat = 14
        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            dot.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2 + dotWidth),
            title.bottomAnchor.constraint(equalTo: centerYAnchor, constant: 1),
            date.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: 8),
            date.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            date.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
            detail.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            detail.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            detail.topAnchor.constraint(equalTo: centerYAnchor, constant: 2),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ issue: Issue, unread: Bool, badge color: NSColor?) {
        title.font = .systemFont(ofSize: TextSize.pt(13), weight: .semibold)
        date.font = .systemFont(ofSize: TextSize.pt(11))
        detail.font = .systemFont(ofSize: TextSize.pt(11))
        dot.font = .systemFont(ofSize: TextSize.pt(8))
        dot.isHidden = !unread
        title.stringValue = issue.title
        date.stringValue = shortDate(issue.updatedAt)
        var parts = ["#\(issue.number)"]
        if !issue.labels.nodes.isEmpty { parts.append(issue.labels.nodes.map(\.name).joined(separator: ", ")) }
        if issue.comments.totalCount ?? 0 > 0 { parts.append("💬 \(issue.comments.totalCount!)") }
        let font = NSFont.systemFont(ofSize: TextSize.pt(11))
        let text = NSMutableAttributedString()
        if let color {
            // The name alone: the owner is the same for nearly every repository.
            let name = String(issue.repository.split(separator: "/").last ?? "")
            text.append(repositoryBadge(name, color: color, font: font))
            text.append(NSAttributedString(string: " ", attributes: [.font: font]))
        }
        text.append(NSAttributedString(string: parts.joined(separator: " · "), attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        text.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: text.length))
        detail.attributedStringValue = text
        toolTip = issue.repository.isEmpty ? issue.title : "\(issue.repository): \(issue.title)"
    }
}

/// `name` in white on a capsule of `color`, sized to sit in a line of `font`.
private func repositoryBadge(_ name: String, color: NSColor, font: NSFont) -> NSAttributedString {
    let textFont = NSFont.systemFont(ofSize: font.pointSize - 1, weight: .semibold)
    let text = NSAttributedString(string: name, attributes: [.font: textFont, .foregroundColor: NSColor.white])
    let padding = (x: (textFont.pointSize * 0.6).rounded(), y: (textFont.pointSize * 0.15).rounded())
    let size = NSSize(width: ceil(text.size().width) + padding.x * 2, height: ceil(textFont.ascender - textFont.descender) + padding.y * 2)
    let image = NSImage(size: size, flipped: false) { rect in
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
        // Capitals centered. Without .usesLineFragmentOrigin the rect's origin is the baseline itself, which
        // draw(at:) would place by the line's height, leading included.
        let baseline = (rect.height - textFont.capHeight) / 2
        text.draw(with: NSRect(x: padding.x, y: baseline, width: rect.width, height: rect.height), options: [])
        return true
    }
    image.accessibilityDescription = name
    let attachment = NSTextAttachment()
    attachment.image = image
    // Centered on the line's lowercase letters.
    attachment.bounds = NSRect(x: 0, y: (font.capHeight - size.height) / 2, width: size.width, height: size.height)
    return NSAttributedString(attachment: attachment)
}

/// Formats yesterday as "Yesterday", in the user's language.
private let relativeDay: DateFormatter = {
    let f = DateFormatter()
    f.dateStyle = .medium
    f.timeStyle = .none
    f.doesRelativeDateFormatting = true
    return f
}()

/// A date as Mail shows it in a list: the time today, then "Yesterday", the weekday within a week, else the date.
func shortDate(_ date: Date, now: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> String {
    if calendar.isDate(date, inSameDayAs: now) { return date.formatted(date: .omitted, time: .shortened) }
    let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
    if days == 1 { return relativeDay.string(from: date) }
    if days > 1 && days < 7 { return date.formatted(.dateTime.weekday(.wide)) }
    return date.formatted(date: .numeric, time: .omitted)
}
