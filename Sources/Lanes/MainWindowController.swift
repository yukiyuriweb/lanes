import AppKit

private extension NSUserInterfaceItemIdentifier {
    static let graph = Self("graph")
    static let description = Self("description")
    static let date = Self("date")
    static let author = Self("author")
    static let hash = Self("hash")
    static let file = Self("file")
}

@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate,
                                  NSTextViewDelegate, NSMenuItemValidation {
    private let commitTable = NSTableView()
    private let fileTable = NSTableView()
    private let textView: NSTextView
    private let textScroll: NSScrollView
    private let mainSplit = NSSplitView()
    private let detailSplit = NSSplitView()
    /// Spins in the title bar while the history or the pull requests load.
    private let spinner = NSProgressIndicator()

    private(set) var repo: URL?
    var onClose: (() -> Void)?
    private var commits: [Commit] = []
    private var rows: [GraphRow] = []
    private var files: [ChangedFile] = []
    /// Pull requests by the commit they're shown on (see `PullRequest.commitHash`).
    private var pullRequests: [String: [PullRequest]] = [:]
    /// The selected commit's pull requests, listed first in the detail list, above "Commit Details" and the files,
    /// so that selecting a commit opens its pull request.
    private var detailPRs: [PullRequest] = []
    /// What the detail list showed before a reload, so reloading the same commit returns to it.
    private enum DetailItem { case pullRequest(url: String), summary, file(path: String) }
    private var restoreDetail: (hash: String, item: DetailItem)?
    /// Whether the text pane shows wrapping prose (a commit's summary or a PR) rather than a diff.
    private var wrapsText = false
    private let proseWidth: CGFloat = 760
    /// Set when the user selects something in the detail list while it loads, so a restore doesn't override it.
    /// Once loaded, it tells whether the selection was picked or restored rather than the default first row.
    private var detailTouched = false
    private var summary: CommitSummary?
    /// The diff in the text pane (nil while it loads), tagged with its `textToken`, so a new text size can
    /// recolor it instead of running git again.
    private var shownDiff: (token: Int, text: String?)?
    /// Bumped when the selected commit changes; guards loading its files and summary.
    private var detailToken = 0
    /// Bumped whenever the text pane is pointed at something else; guards diff loads.
    private var textToken = 0
    /// Bumped on each history reload, so an older reload can't overwrite a newer one.
    private var loadToken = 0
    /// Bumped on each pull request fetch, so an older fetch can't overwrite a newer one.
    private var prToken = 0
    private var loadingHistory = false { didSet { updateSpinner() } }
    private var loadingPRs = false { didSet { updateSpinner() } }
    /// Pull requests (by URL) a "@codex review" comment is being posted on.
    private var postingReviews: Set<String> = [] { didSet { updateSpinner() } }
    /// What the text pane shows (a PR, a summary, a diff), so drawing the same thing again, as a reload or a
    /// new text size does, can keep the scroll position. Nil while it shows nothing.
    private var shownItem: String?
    /// Where the text pane was scrolled to when it last showed `id`.
    private var lastScroll: (id: String, origin: NSPoint)?
    /// A pull request number to select once the history and the pull requests have both loaded.
    private var pendingPR: Int?
    /// The GitHub login `gh` is signed in as; their own reviews and comments don't make a PR unread.
    private var viewer = ""

    private let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy/MM/dd HH:mm"
        return f
    }()

    init() {
        // TextKit 1: PR text uses text tables and blocks, which TextKit 2 can't lay out.
        textView = NSTextView(usingTextLayoutManager: false)
        textView.textContainer?.replaceLayoutManager(PillLayoutManager())
        textView.autoresizingMask = [.width]
        textView.isVerticallyResizable = true
        textView.minSize = .zero
        textScroll = NSScrollView()
        textScroll.hasVerticalScroller = true
        textScroll.documentView = textView
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Lanes"
        // The controller owns the window; AppKit releasing it on close as well would over-release it.
        window.isReleasedWhenClosed = false
        super.init(window: window)
        setUpViews()
        NotificationCenter.default.addObserver(forName: TextSize.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTextSize() }
        }
        textScroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: textScroll.contentView,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.fitProseWidth() }
        }
        window.center()
        // Only one window can own the autosave name; later ones are placed by the app delegate.
        window.setFrameAutosaveName("MainWindow")
        window.tabbingIdentifier = "Lanes"
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError() }

    private func setUpViews() {
        func addColumn(_ id: NSUserInterfaceItemIdentifier, _ title: String, width: CGFloat, flexible: Bool = false) {
            let col = NSTableColumn(identifier: id)
            col.title = title
            col.width = width
            col.minWidth = 30
            col.resizingMask = flexible ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            commitTable.addTableColumn(col)
        }
        addColumn(.graph, String(localized: "Graph"), width: 80)
        addColumn(.description, String(localized: "Description"), width: 600, flexible: true)
        addColumn(.date, String(localized: "Date"), width: TextSize.pt(120))
        addColumn(.author, String(localized: "Author"), width: 130)
        addColumn(.hash, String(localized: "Commit"), width: TextSize.pt(75))

        commitTable.style = .fullWidth
        commitTable.rowHeight = TextSize.pt(22)
        commitTable.intercellSpacing = .zero
        commitTable.usesAlternatingRowBackgroundColors = true
        commitTable.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        commitTable.dataSource = self
        commitTable.delegate = self

        let commitScroll = NSScrollView()
        commitScroll.documentView = commitTable
        commitScroll.hasVerticalScroller = true
        commitScroll.hasHorizontalScroller = true

        let fileCol = NSTableColumn(identifier: .file)
        fileCol.resizingMask = .autoresizingMask
        fileTable.addTableColumn(fileCol)
        fileTable.headerView = nil
        fileTable.style = .fullWidth
        fileTable.rowHeight = TextSize.pt(20)
        fileTable.dataSource = self
        fileTable.delegate = self

        let fileScroll = NSScrollView()
        fileScroll.documentView = fileTable
        fileScroll.hasVerticalScroller = true

        textView.isEditable = false
        textView.delegate = self
        // Links bring their own colors (`linkStyle`), so the Codex pill can look like a button.
        textView.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        textView.isRichText = false
        textView.font = NSFont.monospacedSystemFont(ofSize: TextSize.pane(12), weight: .regular)
        textView.textContainerInset = NSSize(width: 24, height: 20)
        // No wrapping: scroll horizontally like a diff viewer.
        textView.isHorizontallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textScroll.hasHorizontalScroller = true

        detailSplit.isVertical = true
        detailSplit.dividerStyle = .thin
        detailSplit.addArrangedSubview(fileScroll)
        detailSplit.addArrangedSubview(textScroll)
        detailSplit.autosaveName = "DetailSplit"

        mainSplit.isVertical = false
        mainSplit.dividerStyle = .thin
        mainSplit.addArrangedSubview(commitScroll)
        mainSplit.addArrangedSubview(detailSplit)
        mainSplit.autosaveName = "MainSplit"

        window?.contentView = mainSplit

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.toolTip = String(localized: "Loading…")
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 32, height: 28))
        spinner.frame = NSRect(x: 8, y: 6, width: 16, height: 16)
        spinner.autoresizingMask = [.minYMargin, .maxYMargin]
        holder.addSubview(spinner)
        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = holder
        accessory.layoutAttribute = .trailing
        window?.addTitlebarAccessoryViewController(accessory)
        window?.layoutIfNeeded()
        if UserDefaults.standard.object(forKey: "NSSplitView Subview Frames MainSplit") == nil {
            mainSplit.setPosition(480, ofDividerAt: 0)
            detailSplit.setPosition(320, ofDividerAt: 0)
        }
    }

    func windowWillClose(_ notification: Notification) { onClose?() }

    // MARK: - Loading

    /// Shows the repository whose top-level directory is `top`.
    func show(_ top: URL) {
        repo = top
        window?.title = top.lastPathComponent
        window?.subtitle = top.path
        // Lets other apps (such as time trackers) read the repository through the Accessibility API.
        window?.representedURL = top
        commits = []
        rows = []
        pullRequests = [:]
        commitTable.reloadData()
        reload()
    }

    @objc func reload(_ sender: Any? = nil) {
        guard let repo else { return }
        loadToken += 1
        let token = loadToken
        loadingHistory = true
        Task.detached {
            let commits = Git.log(in: repo, limit: 20000)
            let layout = GraphLayout.compute(commits)
            await MainActor.run {
                guard token == self.loadToken else { return }
                self.loadingHistory = false
                self.apply(commits: commits, layout: layout)
            }
        }
        // Fetched separately so the graph never waits on the network.
        prToken += 1
        let prToken = prToken
        loadingPRs = true
        Task.detached {
            Emoji.load(in: repo)   // first, so the PRs show :+1: as 👍 from the start
            let prs = GitHub.pullRequests(in: repo)
            await MainActor.run {
                guard prToken == self.prToken, repo == self.repo else { return }
                self.loadingPRs = false
                self.viewer = prs?.viewer ?? ""
                self.apply(pullRequests: prs?.prs ?? [])
            }
        }
    }

    /// Reloads (so a pull request opened moments ago is fetched), then selects pull request `number`:
    /// its commit in the history and the PR itself in the detail list.
    func revealPullRequest(_ number: Int) {
        pendingPR = number
        reload()
    }

    private func selectPendingPR() {
        guard let number = pendingPR, !loadingHistory, !loadingPRs else { return }
        // Give up if it isn't found, so a later reload (⌘R) doesn't move the selection away from what the user is viewing.
        pendingPR = nil
        guard let pr = pullRequests.values.joined().first(where: { $0.number == number }),
              let index = commits.firstIndex(where: { $0.hash == pr.commitHash }) else { return }
        restoreDetail = (pr.commitHash, .pullRequest(url: pr.url))
        if commitTable.selectedRow == index {
            showDetails(commits[index])
        } else {
            commitTable.selectRowIndexes([index], byExtendingSelection: false)
        }
        // Selecting (synchronously) started loading the commit's details with the PR to select; don't apply it later.
        restoreDetail = nil
        commitTable.scrollRowToVisible(index)
        window?.makeFirstResponder(commitTable)
    }

    private func updateSpinner() {
        if loadingHistory || loadingPRs || !postingReviews.isEmpty { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }

    private func apply(pullRequests prs: [PullRequest]) {
        pullRequests = Dictionary(grouping: prs, by: \.commitHash)
        defer { selectPendingPR() }
        let col = commitTable.column(withIdentifier: .description)
        if col >= 0 { commitTable.reloadData(forRowIndexes: IndexSet(integersIn: 0..<commits.count), columnIndexes: [col]) }

        // Refresh the selected commit's PR rows, keeping the same file or PR selected.
        guard commitTable.selectedRow >= 0 else { return }
        let old = detailPRs
        detailPRs = pullRequests[commits[commitTable.selectedRow].hash] ?? []
        let selected = fileTable.selectedRow
        fileTable.reloadData()
        guard selected >= 0 else { return }   // details still loading; they select a row when done
        let row = selected > old.count ? selected - old.count + detailPRs.count   // a file
            : selected == old.count ? (old.isEmpty && !detailTouched ? 0 : detailPRs.count)   // Commit Details, unless by default and a PR just appeared
            : selected < detailPRs.count ? selected : 0                                         // a PR, or the first row if it's gone
        fileTable.selectRowIndexes([row], byExtendingSelection: false)
        // Selecting the same row again doesn't notify, so redraw an open PR with its new data here.
        if row == selected && row < detailPRs.count { showPullRequest(detailPRs[row]) }
    }

    private func apply(commits: [Commit], layout: (rows: [GraphRow], width: Int)) {
        defer { selectPendingPR() }
        // Keep whatever is selected now (it may have changed since the reload started), along with its detail item.
        let hash = commitTable.selectedRow >= 0 && commitTable.selectedRow < self.commits.count
            ? self.commits[commitTable.selectedRow].hash : nil
        if let hash, let item = selectedDetailItem() { restoreDetail = (hash, item) }
        self.commits = commits
        self.rows = layout.rows
        if let col = commitTable.tableColumn(withIdentifier: .graph) {
            col.width = min(CGFloat(layout.width) * laneWidth + laneInset, 400)
        }
        commitTable.reloadData()
        let index = hash.flatMap { h in commits.firstIndex { $0.hash == h } } ?? (commits.isEmpty ? nil : 0)
        if let index {
            commitTable.selectRowIndexes([index], byExtendingSelection: false)
            commitTable.scrollRowToVisible(index)
        } else {
            showDetails(nil)
        }
        // Reselecting the commit (synchronously) started reloading its details if needed; don't apply it later.
        restoreDetail = nil
        window?.makeFirstResponder(commitTable)
    }

    private func selectedDetailItem() -> DetailItem? {
        let row = fileTable.selectedRow
        if row >= 0 && row < detailPRs.count { return .pullRequest(url: detailPRs[row].url) }
        if row == detailPRs.count { return .summary }
        if row > detailPRs.count && row - 1 - detailPRs.count < files.count { return .file(path: files[row - 1 - detailPRs.count].path) }
        return nil
    }

    private func showDetails(_ commit: Commit?) {
        detailToken += 1
        textToken += 1
        let token = detailToken
        files = []
        // Known now, so the PR rows keep their places while the rest loads.
        detailPRs = commit.flatMap { pullRequests[$0.hash] } ?? []
        summary = nil
        fileTable.reloadData()
        fileTable.deselectAll(nil)
        detailTouched = false
        clearText()
        guard let commit, let repo else { return }
        let restore = restoreDetail?.hash == commit.hash ? restoreDetail?.item : nil
        Task.detached {
            let files = Git.changedFiles(of: commit, in: repo)
            let summary = Git.summary(of: commit, in: repo)
            await MainActor.run {
                guard token == self.detailToken else { return }
                self.files = files
                self.detailPRs = self.pullRequests[commit.hash] ?? []
                self.summary = summary
                // A row the user picked while loading (Commit Details, or a PR row that arrived first) stays selected.
                // Read it before reloading, which clears the selection.
                let picked = self.detailTouched ? max(self.fileTable.selectedRow, 0) : nil
                self.fileTable.reloadData()
                var row = picked ?? 0
                switch self.detailTouched ? nil : restore {
                case .pullRequest(let url)?: row = self.detailPRs.firstIndex { $0.url == url } ?? 0
                case .summary?: row = self.detailPRs.count
                case .file(let path)?: row = self.files.firstIndex { $0.path == path }.map { $0 + 1 + self.detailPRs.count } ?? 0
                case nil: break
                }
                // The row may already be selected (clicked while loading), in which case no selection change fires.
                let changes = self.fileTable.selectedRow != row
                self.fileTable.selectRowIndexes([row], byExtendingSelection: false)
                if !changes { self.showDetailRow(row) }
                // Selecting set it; keep it only if the row wasn't the default, so PRs arriving later can replace a default summary.
                self.detailTouched = picked != nil || restore != nil
            }
        }
    }

    private func showFileDiff(_ file: ChangedFile) {
        guard let repo, commitTable.selectedRow >= 0 else { return }
        let commit = commits[commitTable.selectedRow]
        textToken += 1
        let token = textToken
        shownDiff = (token, nil)
        Task.detached {
            let diff = Git.diff(of: commit, file: file, in: repo)
            await MainActor.run {
                guard token == self.textToken else { return }
                self.shownDiff = (token, diff)
                self.setText(colorizeDiff(diff), item: "diff \(commit.hash) \(file.path)")
            }
        }
    }

    private func showPullRequest(_ pr: PullRequest) {
        // Recorded for PRs of any state, so a closed PR the user has read doesn't turn unread if it's reopened.
        let wasUnread = SeenActivity.isUnread(pr, viewer: viewer)
        SeenActivity.markSeen(pr, viewer: viewer)
        if wasUnread {
            let col = commitTable.column(withIdentifier: .description)
            if commitTable.selectedRow >= 0 && col >= 0 {
                commitTable.reloadData(forRowIndexes: [commitTable.selectedRow], columnIndexes: [col])
            }
            if let row = detailPRs.firstIndex(where: { $0.url == pr.url }) {
                fileTable.reloadData(forRowIndexes: [row], columnIndexes: [0])
            }
        }
        textToken += 1
        setText(renderPullRequest(pr, dateFormatter: dateFormatter), item: "pr \(pr.url)", wraps: true)
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let pr = CodexReviewLink.pullRequest(from: link) else { return false }   // false: open it as usual
        requestCodexReview(pr)
        return true
    }

    /// The open pull request the text pane shows, if any.
    private var shownOpenPR: PullRequest? {
        let row = fileTable.selectedRow
        return row >= 0 && row < detailPRs.count && detailPRs[row].state == "OPEN" ? detailPRs[row] : nil
    }

    /// The menu command, so the request can be made from the keyboard too.
    @objc func askCodexToReview(_ sender: Any?) {
        if let pr = shownOpenPR { requestCodexReview(pr.url) }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.action != #selector(askCodexToReview(_:)) || (shownOpenPR.map { !postingReviews.contains($0.url) } ?? false)
    }

    /// Comments "@codex review" on the pull request at `url`, after the user confirms, then reloads to show it.
    private func requestCodexReview(_ url: String) {
        guard let repo, let window, !postingReviews.contains(url),
              let pr = pullRequests.values.joined().first(where: { $0.url == url }) else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Ask Codex to review pull request #\(pr.number)?")
        alert.informativeText = String(localized: "This posts the comment “@codex review” on GitHub.")
        alert.addButton(withTitle: String(localized: "Post Comment"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            self.postingReviews.insert(url)
            Task.detached {
                let posted = GitHub.comment("@codex review", on: url, in: repo)
                await MainActor.run {
                    self.postingReviews.remove(url)
                    guard repo == self.repo else { return }
                    if posted { return self.reload() }
                    let failed = NSAlert()
                    failed.messageText = String(localized: "Couldn’t post the comment")
                    failed.informativeText = String(localized: "Check that the gh command is installed and signed in to GitHub.")
                    failed.beginSheetModal(for: window)
                }
            }
        }
    }

    /// Redraws everything at the new text size, keeping the selection and what the text pane shows.
    private func applyTextSize() {
        commitTable.rowHeight = TextSize.pt(22)
        fileTable.rowHeight = TextSize.pt(20)
        // Dates and hashes have a fixed length, so their columns follow the text size; the description
        // column gives or takes the difference, so the table keeps its width.
        if let date = commitTable.tableColumn(withIdentifier: .date), let hash = commitTable.tableColumn(withIdentifier: .hash),
           let description = commitTable.tableColumn(withIdentifier: .description) {
            let growth = TextSize.pt(120) + TextSize.pt(75) - date.width - hash.width
            date.width = TextSize.pt(120)
            hash.width = TextSize.pt(75)
            description.width = max(description.minWidth, description.width - growth)
        }
        textView.font = NSFont.monospacedSystemFont(ofSize: TextSize.pane(12), weight: .regular)
        if commitTable.numberOfRows > 0 {
            commitTable.reloadData(forRowIndexes: IndexSet(integersIn: 0..<commitTable.numberOfRows),
                                   columnIndexes: IndexSet(integersIn: 0..<commitTable.numberOfColumns))
        }
        if fileTable.numberOfRows > 0 {
            fileTable.reloadData(forRowIndexes: IndexSet(integersIn: 0..<fileTable.numberOfRows), columnIndexes: [0])
        }
        if let diff = shownDiff, diff.token == textToken {
            // A loading diff will be drawn at the new size when it arrives.
            if let text = diff.text, let item = shownItem { setText(colorizeDiff(text), item: item) }
        } else if fileTable.selectedRow >= 0 {
            showDetailRow(fileTable.selectedRow)
        }
    }

    private func fitProseWidth() {
        guard wrapsText else { return }
        let available = textScroll.contentSize.width - 2 * textView.textContainerInset.width
        textView.textContainer?.containerSize = NSSize(width: max(min(available, TextSize.pane(proseWidth)), 100), height: CGFloat.greatestFiniteMagnitude)
    }

    private func showSummary() {
        textToken += 1
        guard let summary else { return clearText() }
        setText(renderCommit(summary, dateFormatter: dateFormatter), item: "summary \(summary.hash)", wraps: true)
    }

    /// Diffs scroll horizontally; prose (summaries, PR conversations) wraps to the pane's width, up to
    /// `proseWidth` so lines stay easy to read however wide the window gets.
    /// Showing the `item` the pane last showed keeps its scroll position; anything else starts at the top.
    private func setText(_ text: NSAttributedString, item: String, wraps: Bool = false) {
        rememberScroll()
        wrapsText = wraps
        textView.isHorizontallyResizable = !wraps
        textView.textContainer?.widthTracksTextView = false
        if wraps {
            textView.frame.size.width = textScroll.contentSize.width
            fitProseWidth()
        } else {
            textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        }
        textView.textStorage?.setAttributedString(text)
        shownItem = item
        if let last = lastScroll, last.id == item, let container = textView.textContainer {
            // Lay the text out first, so the scroll view knows how far down it can go.
            textView.layoutManager?.ensureLayout(for: container)
            textView.scroll(last.origin)
        } else {
            textView.scroll(.zero)
        }
    }

    private func clearText() {
        rememberScroll()
        shownItem = nil
        textView.string = ""
    }

    private func rememberScroll() {
        if let shownItem { lastScroll = (shownItem, textScroll.contentView.bounds.origin) }
    }

    // MARK: - Table data source / delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === commitTable ? commits.count : (commits.isEmpty ? 0 : 1 + detailPRs.count + files.count)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier else { return nil }

        if tableView === fileTable {
            let cell = tableView.makeView(withIdentifier: .file, owner: nil) as? NSTableCellView
                ?? makeTextCell(.file, font: .systemFont(ofSize: TextSize.pt(12)))
            if row < detailPRs.count {
                let pr = detailPRs[row]
                let label = NSMutableAttributedString(
                    string: String(localized: "Pull Request #\(pr.number)"),
                    attributes: [.font: NSFont.boldSystemFont(ofSize: TextSize.pt(12)), .foregroundColor: prColor(pr)])
                if SeenActivity.isUnread(pr, viewer: viewer) {
                    label.append(NSAttributedString(string: "  ●", attributes: [.font: NSFont.systemFont(ofSize: TextSize.pt(10)), .foregroundColor: NSColor.systemBlue]))
                }
                cell.textField?.attributedStringValue = label
                cell.toolTip = pr.title
            } else if row == detailPRs.count {
                cell.textField?.attributedStringValue = NSAttributedString(
                    string: String(localized: "Commit Details"), attributes: [.font: NSFont.boldSystemFont(ofSize: TextSize.pt(12))])
                cell.toolTip = nil
            } else {
                let f = files[row - 1 - detailPRs.count]
                let s = NSMutableAttributedString(string: f.status + "  ", attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: TextSize.pt(12), weight: .bold),
                    .foregroundColor: statusColor(f.status),
                ])
                let name = f.oldPath.map { "\($0) → \(f.path)" } ?? f.path
                s.append(NSAttributedString(string: name, attributes: [.font: NSFont.systemFont(ofSize: TextSize.pt(12))]))
                // An attributed string without a paragraph style wraps, and the row height is fixed,
                // so long paths would spill over neighboring rows. Keep one line and elide the middle
                // of the path, so both its top directory and the file name stay visible.
                let para = NSMutableParagraphStyle()
                para.lineBreakMode = .byTruncatingMiddle
                s.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: s.length))
                cell.textField?.attributedStringValue = s
                cell.toolTip = name
            }
            return cell
        }

        let commit = commits[row]
        switch id {
        case .graph:
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? GraphCellView ?? {
                let c = GraphCellView()
                c.identifier = id
                return c
            }()
            cell.row = rows[row]
            return cell
        case .description:
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? DescriptionCellView ?? {
                let c = DescriptionCellView()
                c.identifier = id
                return c
            }()
            cell.color = Palette.color(rows[row].color)
            cell.commit = commit
            cell.pullRequests = pullRequests[commit.hash] ?? []
            cell.unread = Set(cell.pullRequests.filter { SeenActivity.isUnread($0, viewer: viewer) }.map(\.url))
            cell.toolTip = commit.subject
            return cell
        default:
            let font: NSFont = id == .hash
                ? .monospacedSystemFont(ofSize: TextSize.pt(11), weight: .regular)
                : .monospacedDigitSystemFont(ofSize: TextSize.pt(12), weight: .regular)
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? makeTextCell(id, font: font)
            cell.textField?.font = font   // a reused cell may have been made at another text size
            switch id {
            case .date: cell.textField?.stringValue = dateFormatter.string(from: commit.date)
            case .author:
                cell.textField?.stringValue = commit.author
                cell.toolTip = "\(commit.author) <\(commit.email)>"
            default: cell.textField?.stringValue = String(commit.hash.prefix(8))
            }
            return cell
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let table = notification.object as? NSTableView else { return }
        if table === commitTable {
            showDetails(table.selectedRow >= 0 ? commits[table.selectedRow] : nil)
        } else {
            if table.selectedRow >= 0 { detailTouched = true }
            showDetailRow(table.selectedRow)
        }
    }

    /// Shows a row of the detail list: a pull request, the commit summary, or a file's diff.
    private func showDetailRow(_ row: Int) {
        if row >= 0 && row < detailPRs.count {
            showPullRequest(detailPRs[row])
        } else if row == detailPRs.count {
            showSummary()
        } else if row > detailPRs.count {
            showFileDiff(files[row - 1 - detailPRs.count])
        }
    }

    private func statusColor(_ status: String) -> NSColor {
        switch status {
        case "A": return .systemGreen
        case "D": return .systemRed
        case "R", "C": return .systemBlue
        default: return .systemOrange
        }
    }
}
