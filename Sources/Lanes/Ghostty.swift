import Foundation

/// Opens Ghostty tabs through its AppleScript dictionary (Ghostty 1.4 and later).
enum Ghostty {
    private static let script = """
        on run argv
            tell application "Ghostty"
                set cfg to new surface configuration
                set initial working directory of cfg to item 1 of argv
                set initial input of cfg to item 2 of argv
                if (count of windows) > 0 then
                    new tab in front window with configuration cfg
                else
                    new window with configuration cfg
                end if
                activate
            end tell
        end run
        """

    /// Opens a tab in the front window (or a window, if there's none) whose shell starts in `directory` and is
    /// sent `input`, as if pasted. Blocks until Ghostty
    /// answers (or the user answers the Automation prompt), so call it off the main thread.
    static func openTab(in directory: URL, typing input: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script, directory.path, input]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}
