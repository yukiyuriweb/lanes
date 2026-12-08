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
final class RepositoryViewController: NSViewController, ContentController, NSTableViewDataSource, NSTableViewDelegate,
                                     NSTextViewDelegate, NSMenuItemValidation {
    private let commitTable = NSTableView()
    private let fileTable = NSTableView()
    /// Above the files: the commit's pull requests and the commit itself, one of which the text pane shows
    /// while no file is selected.
    private let picker = DetailPicker()
    /// How many files changed and lines were added and deleted, above the files.
    private let changesLabel = NSTextField(labelWithString: "")
    /// Set while the detail selection changes from code, so the table's notification doesn't act on it again.
    private var choosingDetail = false
    private let textView: NSTextView
    private let textScroll: NSScrollView
    private let mainSplit = NSSplitView()
    private let detailSplit = NSSplitView()

    private(set) var repo: URL?
    var loadingDidChange: (() -> Void)?
    private var commits: [Commit] = []
    private var rows: [GraphRow] = []
    private var files: [ChangedFile] = []
    /// Pull requests by the commit they're shown on (see `PullRequest.commitHash`).
    private var pullRequests: [String: [PullRequest]] = [:]
    /// The selected commit's pull requests, offered first by the picker, so that selecting a commit opens its pull request.
    private var detailPRs: [PullRequest] = []
    /// What the detail list showed before a reload, so reloading the same commit returns to it.
    private enum DetailItem { case pullRequest(url: String), summary, file(path: String) }
    private var restoreDetail: (hash: String, item: DetailItem)?
    /// Whether the text pane shows wrapping prose (a commit's summary or a PR) rather than a diff.
    private var wrapsText = false
    private let proseWidth: CGFloat = 760
    /// Set when the user picks something in the detail pane while it loads, so a restore doesn't override it.
    /// Once loaded, it tells whether the selection was picked or restored rather than the default.
    private var detailTouched = false
    private var summary: CommitSummary? {
        didSet { fileStats = Dictionary((summary?.files ?? []).map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first }) }
    }
    /// The summary's line counts by path, for the file rows.
    private var fileStats: [String: CommitSummary.FileStat] = [:]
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
    /// Pull requests (by URL) a Ghostty tab is being opened for, so repeated clicks open one tab.
    private var openingGeminiTabs: Set<String> = []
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

    init(repository top: URL) {
        // TextKit 1: PR text uses text tables and blocks, which TextKit 2 can't lay out.
        textView = NSTextView(usingTextLayoutManager: false)
        textView.textContainer?.replaceLayoutManager(PillLayoutManager())
        textView.autoresizingMask = [.width]
        textView.isVerticallyResizable = true
        textView.minSize = .zero
        textScroll = NSScrollView()
        textScroll.hasVerticalScroller = true
        textScroll.documentView = textView
        super.init(nibName: nil, bundle: nil)
        NotificationCenter.default.addObserver(forName: TextSize.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTextSize() }
        }
        textScroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: textScroll.contentView,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.fitProseWidth() }
        }
        show(top)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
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

        picker.onSelect = { [weak self] index in self?.pickerChose(index) }
        changesLabel.textColor = .secondaryLabelColor
        changesLabel.lineBreakMode = .byTruncatingTail
        let filesPane = FilesPaneView()
        for v in [picker, changesLabel, fileScroll] {
            v.translatesAutoresizingMaskIntoConstraints = false
            filesPane.addSubview(v)
        }
        NSLayoutConstraint.activate([
            picker.topAnchor.constraint(equalTo: filesPane.topAnchor, constant: 10),
            picker.leadingAnchor.constraint(equalTo: filesPane.leadingAnchor, constant: 10),
            // With more pull requests than fit, their choices shrink (see DetailPicker) rather than overflow.
            picker.trailingAnchor.constraint(lessThanOrEqualTo: filesPane.trailingAnchor, constant: -10),
            changesLabel.topAnchor.constraint(equalTo: picker.bottomAnchor, constant: 10),
            changesLabel.leadingAnchor.constraint(equalTo: filesPane.leadingAnchor, constant: 14),
            changesLabel.trailingAnchor.constraint(lessThanOrEqualTo: filesPane.trailingAnchor, constant: -14),
            fileScroll.topAnchor.constraint(equalTo: changesLabel.bottomAnchor, constant: 4),
            fileScroll.leadingAnchor.constraint(equalTo: filesPane.leadingAnchor),
            fileScroll.trailingAnchor.constraint(equalTo: filesPane.trailingAnchor),
            fileScroll.bottomAnchor.constraint(equalTo: filesPane.bottomAnchor),
        ])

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
        detailSplit.addArrangedSubview(filesPane)
        detailSplit.addArrangedSubview(textScroll)
        detailSplit.autosaveName = "DetailSplit"

        mainSplit.isVertical = false
        mainSplit.dividerStyle = .thin
        mainSplit.addArrangedSubview(commitScroll)
        mainSplit.addArrangedSubview(detailSplit)
        mainSplit.autosaveName = "MainSplit"

        mainSplit.frame = NSRect(x: 0, y: 0, width: 1000, height: 760)
        view = mainSplit
    }

    /// Without saved divider positions, the panes start out at sizes that suit a new window.
    private var placedDividers = UserDefaults.standard.object(forKey: "NSSplitView Subview Frames MainSplit") != nil

    override func viewDidLayout() {
        super.viewDidLayout()
        guard !placedDividers, mainSplit.bounds.height > 0 else { return }
        placedDividers = true
        mainSplit.setPosition(480, ofDividerAt: 0)
        detailSplit.setPosition(320, ofDividerAt: 0)
    }

    // MARK: - Loading

    /// Shows the repository whose top-level directory is `top`.
    private func show(_ top: URL) {
        repo = top
        commits = []
        rows = []
        pullRequests = [:]
        commitTable.reloadData()
        reload()
    }

    func reload() {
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
        view.window?.makeFirstResponder(commitTable)
    }

    var isLoading: Bool { loadingHistory || loadingPRs || !postingReviews.isEmpty }

    private func updateSpinner() { loadingDidChange?() }

    private func apply(pullRequests prs: [PullRequest]) {
        pullRequests = Dictionary(grouping: prs, by: \.commitHash)
        defer { selectPendingPR() }
        let col = commitTable.column(withIdentifier: .description)
        if col >= 0 { commitTable.reloadData(forRowIndexes: IndexSet(integersIn: 0..<commits.count), columnIndexes: [col]) }

        // Refresh the selected commit's pull requests, keeping the same file or PR shown.
        guard commitTable.selectedRow >= 0 else { return }
        let current = selectedDetailItem()
        detailPRs = pullRequests[commits[commitTable.selectedRow].hash] ?? []
        updatePicker()
        switch current {
        case nil:
            break   // details still loading; they pick what to show when done
        case .pullRequest(let url)?:
            // The same PR with its new data, or the default if it's gone.
            showDetail(detailPRs.contains { $0.url == url } ? current! : defaultDetailItem)
        case .summary?:
            // A PR that just appeared replaces the summary shown by default.
            showDetail(detailTouched ? .summary : defaultDetailItem)
        case .file?:
            break
        }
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
        // Unless the focus is elsewhere, such as in the sidebar, where moving it would stop arrow keys from stepping through it.
        if let window = view.window, !((window.firstResponder as? NSView).map { !$0.isDescendant(of: view) } ?? false) {
            window.makeFirstResponder(commitTable)
        }
    }

    private func selectedDetailItem() -> DetailItem? {
        let row = fileTable.selectedRow
        if row >= 0 && row < files.count { return .file(path: files[row].path) }
        guard let index = picker.selectedIndex else { return nil }
        return index < detailPRs.count ? .pullRequest(url: detailPRs[index].url) : .summary
    }

    /// What a commit opens to: its first pull request, or else the commit itself.
    private var defaultDetailItem: DetailItem { detailPRs.first.map { .pullRequest(url: $0.url) } ?? .summary }

    /// Shows `item` in the text pane and marks it in the picker or the file list, whichever holds it.
    private func showDetail(_ item: DetailItem) {
        choosingDetail = true
        defer { choosingDetail = false }
        switch item {
        case .pullRequest(let url):
            guard let index = detailPRs.firstIndex(where: { $0.url == url }) else { return showDetail(.summary) }
            fileTable.deselectAll(nil)
            picker.selectedIndex = index
            showPullRequest(detailPRs[index])
        case .summary:
            fileTable.deselectAll(nil)
            picker.selectedIndex = detailPRs.count
            showSummary()
        case .file(let path):
            guard let row = files.firstIndex(where: { $0.path == path }) else { return showDetail(defaultDetailItem) }
            picker.selectedIndex = nil
            fileTable.selectRowIndexes([row], byExtendingSelection: false)
            fileTable.scrollRowToVisible(row)
            showFileDiff(files[row])
        }
    }

    private func pickerChose(_ index: Int) {
        detailTouched = true
        showDetail(index < detailPRs.count ? .pullRequest(url: detailPRs[index].url) : .summary)
    }

    /// One choice per pull request, colored by its state and with a blue dot while unread, then the commit.
    private func updatePicker() {
        let font = NSFont.systemFont(ofSize: TextSize.pt(13), weight: .medium)
        let dot = NSFont.systemFont(ofSize: TextSize.pt(8))
        var items = detailPRs.map { pr in
            let title = NSMutableAttributedString(string: "● ", attributes: [.font: dot, .foregroundColor: prColor(pr),
                                                                             .baselineOffset: 1.5])
            title.append(NSAttributedString(string: String(localized: "PR #\(pr.number)"), attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
            if SeenActivity.isUnread(pr, viewer: viewer) {
                title.append(NSAttributedString(string: " ●", attributes: [.font: dot, .foregroundColor: NSColor.systemBlue,
                                                                          .baselineOffset: 1.5]))
            }
            return DetailPicker.Item(title: title, toolTip: "\(prStateName(pr)): \(pr.title)")
        }
        items.append(DetailPicker.Item(title: NSAttributedString(string: String(localized: "Commit"),
                                                                 attributes: [.font: font, .foregroundColor: NSColor.labelColor]),
                                       toolTip: String(localized: "The commit’s message, author and parents")))
        let selected = picker.selectedIndex
        picker.items = items
        picker.selectedIndex = selected.map { min($0, items.count - 1) }
    }

    /// "3 files changed  +10 −2" for the files below it.
    private func updateChangesLabel() {
        guard summary != nil || !files.isEmpty else { return changesLabel.stringValue = "" }
        let count = files.count == 1 ? String(localized: "1 file changed") : String(localized: "\(files.count) files changed")
        let stats = summary?.files ?? []
        let added = stats.compactMap(\.added).reduce(0, +), deleted = stats.compactMap(\.deleted).reduce(0, +)
        let text = NSMutableAttributedString(string: count + "   ", attributes: [.foregroundColor: NSColor.secondaryLabelColor])
        text.append(NSAttributedString(string: "+\(added)", attributes: [.foregroundColor: NSColor.systemGreen]))
        text.append(NSAttributedString(string: " −\(deleted)", attributes: [.foregroundColor: NSColor.systemRed]))
        text.addAttribute(.font, value: NSFont.systemFont(ofSize: TextSize.pt(11), weight: .medium),
                          range: NSRange(location: 0, length: text.length))
        changesLabel.attributedStringValue = text
    }

    private func showDetails(_ commit: Commit?) {
        detailToken += 1
        textToken += 1
        let token = detailToken
        files = []
        // Known now, so a pull request can show while the rest loads.
        detailPRs = commit.flatMap { pullRequests[$0.hash] } ?? []
        summary = nil
        choosingDetail = true
        fileTable.reloadData()
        fileTable.deselectAll(nil)
        choosingDetail = false
        picker.selectedIndex = nil
        updatePicker()
        updateChangesLabel()
        picker.isHidden = commit == nil
        detailTouched = false
        clearText()
        guard let commit, let repo else { return }
        let restore = restoreDetail?.hash == commit.hash ? restoreDetail?.item : nil
        if case .file? = restore {} else if !detailPRs.isEmpty { showDetail(restore ?? defaultDetailItem) }
        Task.detached {
            let files = Git.changedFiles(of: commit, in: repo)
            let summary = Git.summary(of: commit, in: repo)
            await MainActor.run {
                guard token == self.detailToken else { return }
                // What the user picked while loading (a PR, or the commit) stays; else what was restored, or the default.
                let picked = self.detailTouched ? self.selectedDetailItem() : nil
                self.files = files
                self.detailPRs = self.pullRequests[commit.hash] ?? []
                self.summary = summary
                self.choosingDetail = true
                self.fileTable.reloadData()
                self.choosingDetail = false
                self.updatePicker()
                self.updateChangesLabel()
                self.showDetail(picked ?? restore ?? self.defaultDetailItem)
                // Kept only if it wasn't the default, so PRs arriving later can replace a default summary.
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
            updatePicker()
        }
        textToken += 1
        setText(renderPullRequest(pr, dateFormatter: dateFormatter), item: "pr \(pr.url)", wraps: true)
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let request = ReviewLink.request(from: link) else { return false }   // false: open it as usual
        switch request.reviewer {
        case .gemini: requestGeminiReview(request.pr)
        case .codex: requestCodexReview(request.pr)
        }
        return true
    }

    /// The open pull request the text pane shows, if any.
    private var shownOpenPR: PullRequest? {
        guard case .pullRequest(let url)? = selectedDetailItem() else { return nil }
        return detailPRs.first { $0.url == url && $0.state == "OPEN" }
    }

    /// The menu commands, so the requests can be made from the keyboard too.
    @objc func askGeminiToReview(_ sender: Any?) {
        if let pr = shownOpenPR { requestGeminiReview(pr.url) }
    }

    @objc func askCodexToReview(_ sender: Any?) {
        if let pr = shownOpenPR { requestCodexReview(pr.url) }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(askGeminiToReview(_:)): return shownOpenPR.map { !openingGeminiTabs.contains($0.url) } ?? false
        case #selector(askCodexToReview(_:)): return shownOpenPR.map { !postingReviews.contains($0.url) } ?? false
        default: return true
        }
    }

    /// Opens a Ghostty tab in the repository that runs `agy -i "/pr-review <number>"`, so Gemini reviews
    /// the pull request at `url` with the user's own skill. It's typed into the user's shell rather than run as
    /// the tab's command, so the shell's PATH finds `agy` and the tab stays open after it exits.
    private func requestGeminiReview(_ url: String) {
        guard let repo, !openingGeminiTabs.contains(url),
              let pr = pullRequests.values.joined().first(where: { $0.url == url }) else { return }
        let input = "agy -i '/pr-review \(pr.number)'\n"
        openingGeminiTabs.insert(url)
        Task.detached {
            let opened = Ghostty.openTab(in: repo, typing: input)
            await MainActor.run {
                self.openingGeminiTabs.remove(url)
                guard !opened else { return }
                // The Automation prompt can keep osascript waiting; by then the view may show another
                // repository or have left its window.
                guard repo == self.repo, let window = self.view.window, window.isVisible else { return }
                let failed = NSAlert()
                failed.messageText = String(localized: "Couldn’t open Ghostty")
                failed.informativeText = String(localized: "Check that Ghostty is installed and that Lanes may control it in System Settings > Privacy & Security > Automation.")
                failed.beginSheetModal(for: window)
            }
        }
    }

    /// Comments "@codex review" on the pull request at `url`, after the user confirms, then reloads to show it.
    private func requestCodexReview(_ url: String) {
        guard let repo, let window = view.window, !postingReviews.contains(url),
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
        if !commits.isEmpty {
            updatePicker()
            updateChangesLabel()
        }
        if let diff = shownDiff, diff.token == textToken {
            // A loading diff will be drawn at the new size when it arrives.
            if let text = diff.text, let item = shownItem { setText(colorizeDiff(text), item: item) }
        } else if let item = selectedDetailItem() {
            showDetail(item)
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
        tableView === commitTable ? commits.count : files.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier else { return nil }

        if tableView === fileTable {
            let cell = tableView.makeView(withIdentifier: .file, owner: nil) as? FileCellView ?? {
                let c = FileCellView()
                c.identifier = .file
                return c
            }()
            let f = files[row]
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
            cell.setStats(fileStats[f.path])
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
        } else if !choosingDetail {
            // Clicking below the files leaves none selected; show what the commit opens to instead.
            if table.selectedRow >= 0 { detailTouched = true }
            showDetail(table.selectedRow >= 0 ? .file(path: files[table.selectedRow].path) : defaultDetailItem)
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

/// The column of the picker and the files, on the background the file list had on its own.
private final class FilesPaneView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        dirtyRect.fill()
    }
}

/// A changed file: its status and path, with the lines added and deleted at the right.
@MainActor
private final class FileCellView: NSTableCellView {
    private let stats = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        let name = NSTextField(labelWithString: "")
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stats.setContentCompressionResistancePriority(.required, for: .horizontal)
        stats.setContentHuggingPriority(.required, for: .horizontal)
        for v in [name, stats] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        textField = name
        NSLayoutConstraint.activate([
            name.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            name.centerYAnchor.constraint(equalTo: centerYAnchor),
            stats.leadingAnchor.constraint(greaterThanOrEqualTo: name.trailingAnchor, constant: 8),
            stats.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stats.firstBaselineAnchor.constraint(equalTo: name.firstBaselineAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    /// `+added −deleted`, leaving out a zero; nothing for a binary file or while the counts load.
    func setStats(_ stat: CommitSummary.FileStat?) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: TextSize.pt(11), weight: .regular)
        let text = NSMutableAttributedString()
        if let added = stat?.added, added > 0 {
            text.append(NSAttributedString(string: "+\(added)", attributes: [.font: font, .foregroundColor: NSColor.systemGreen]))
        }
        if let deleted = stat?.deleted, deleted > 0 {
            if text.length > 0 { text.append(NSAttributedString(string: " ", attributes: [.font: font])) }
            text.append(NSAttributedString(string: "−\(deleted)", attributes: [.font: font, .foregroundColor: NSColor.systemRed]))
        }
        stats.attributedStringValue = text
    }
}
