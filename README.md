# Lanes

A lightweight, native macOS viewer for Git history — the commit graph from VS Code's Git Graph extension, as a standalone app.

Every commit's message, refs, date, author and hash are shown in the list at all times; no hovering required.

- Commit graph with colored lanes, merges and branch/tag labels
- Click a commit to see its message, author, committer and parents, and the lines added and deleted in each changed file
- Selecting a commit opens its pull request, or its message when it has none; switch between them in the capsule above the changed files, each listed with its lines added and deleted, and click a file to see its diff
- GitHub pull requests on the graph: a `#N` badge on each PR's commit, colored by state, with approval, unresolved review threads and a blue dot for new reviews or comments you haven't opened; select it to read the reviews and comments, or to ask Gemini or Codex for a review on an open PR (needs the [GitHub CLI](https://cli.github.com), signed in). Asking Gemini opens a [Ghostty](https://ghostty.org) tab in the repository that runs `agy -i "/pr-review <number>"`
- A daily GitHub activity timeline across repositories, with a fixed 24-hour scale, action counts, and links to GitHub
- The open issues of every repository in the sidebar in one list, newest activity first, with a blue dot for new comments; select one to read it
- One window with a sidebar that lists GitHub Activity, Issues and your repositories; hide it to give the graph the whole window
- Tabs, each showing its own sidebar item (⌘T, ⌘1–⌘9 switch tabs); tabs can be moved into separate windows
- Written in Swift with AppKit only — no Electron, no dependencies

Lanes leaves your Git repositories untouched. On GitHub, Lanes can post an “@codex review” comment after you confirm. To ask Gemini, it controls Ghostty, which macOS asks you to allow the first time.

## Requirements

- macOS 26 or later
- Xcode or the Xcode Command Line Tools (Swift 6.2+)

## Build

```sh
./build.sh
```

This produces `build/Lanes.app`. `./build.sh --install` also copies it to `~/Applications`.

## Usage

- Launch the app and choose a repository folder (⌘O). It's added to the sidebar's Repositories and shown in the front window. Right-click a repository to open it in a new tab, show it in Finder or remove it from the sidebar.
- Hide or show the sidebar with the toolbar button or View → Hide Sidebar (⌃⌘S).
- The repositories in the sidebar, and the windows and tabs that were open with what each showed, their positions and sizes, come back on the next launch.
- From a terminal: `open -a Lanes .`
- `open "lanes://open?repo=/path/to/repo&pr=12"` shows the repository and selects pull request #12 (reloading first if the repository is already open), e.g. right after creating the PR from a script or a coding agent. Without `pr`, it just opens the repository. The PR has to be one Lanes shows on the graph, that is, among the 50 most recently updated.
- ⌘R reloads the history and pull requests (e.g. after committing from the terminal, or to check for new reviews).
- ⌘+ / ⌘− / ⌘0 make the text bigger, smaller or back to the default size, in every window.

The most recent 20,000 commits across all local branches, remote branches and tags are shown.

## Issues

Select **Issues** in the sidebar to see the open issues of every repository in the sidebar, most recently updated first, each with a badge in its repository's color. Open **Issues** to pick one repository and see only its issues; ⌘R refreshes. Each repository keeps its color, shown as its icon in the sidebar. Select an issue to read its description and comments; double-click it to open it on GitHub, or right-click to copy its link. A blue dot marks issues with a comment (or opened by someone else) you haven't read yet.

Issues come from GitHub through the [GitHub CLI](https://cli.github.com), up to the 100 most recently updated per repository. Repositories that aren't on GitHub, or that `gh` can't read, are listed below the issues.

## GitHub activity

Select **Activity** in the sidebar, or choose **View → GitHub Activity** (⇧⌘A). The timeline starts with today and uses your Mac’s time zone. Use the arrow buttons in the toolbar or the ← and → keys to browse days, and ⌘R to refresh. The timeline on the left uses a fixed 00:00–24:00 scale. Each dot marks an event at its local time. The event stream on the right scrolls independently and links to GitHub. Select an hour in the chart to jump to the corresponding events. The summary counts issues, pull requests, reviews, comments, and pushes. Each push counts as one event.

GitHub Activity uses the active GitHub.com account in the [GitHub CLI](https://cli.github.com). To connect an account, run `gh auth login --hostname github.com` in Terminal, then reload. Private activity depends on the CLI credentials’ access. GitHub’s [Events API](https://docs.github.com/en/rest/activity/events) returns up to 300 events from the past 30 days, with a delay of up to six hours.

Activity is saved per GitHub account in `~/Library/Application Support/Lanes/GitHub Activity` whenever the feed is loaded. The archive includes the event metadata displayed in the app, including accessible private activity. Earlier saved days remain available after they leave GitHub's feed.

Red and blue indicate activity above and below average. The daily summary colors its total, and the timeline shades each hour’s background. The average uses the preceding 28 calendar days with complete coverage, including days with zero events. If fewer than five qualify, it adds the nearest complete days from the following 28 calendar days until it reaches five. The selected day is excluded, and comparison requires five qualifying days. Recent or incomplete periods are shaded only if the events already received exceed the full-period average. Hover over an hour to see its count and average.

## License

[MIT](LICENSE)
