import AppKit
import Foundation

/// Focuses terminal windows and selects specific tabs
final class WindowFocuser {

    static let shared = WindowFocuser()

    func focus(group: TerminalGroup, tab: TerminalTab) {
        switch group.app {
        case .terminal:
            focusTerminalApp(windowID: group.windowID, tabIndex: tab.tabIndex)
        case .iterm:
            focusITerm(windowID: group.windowID, tabIndex: tab.tabIndex)
        case .ghostty:
            focusGhostty(windowID: group.windowID, tabIndex: tab.tabIndex)
        default:
            focusGenericApp(bundleIdentifier: group.app.bundleIdentifier)
        }
    }

    // MARK: - Terminal.app

    private func focusTerminalApp(windowID: String, tabIndex: Int) {
        let script = """
        tell application "Terminal"
            activate
            repeat with w in windows
                if (id of w as text) is "\(windowID)" then
                    set index of w to 1
                    set selected tab of w to tab \(tabIndex + 1) of w
                    return true
                end if
            end repeat
            return false
        end tell
        """

        let appleScript = NSAppleScript(source: script)
        var error: NSDictionary?
        appleScript?.executeAndReturnError(&error)

        if let error = error {
            print("[WindowFocuser] Error: \(error)")
        }
    }

    // MARK: - iTerm2

    private func focusITerm(windowID: String, tabIndex: Int) {
        let script = """
        tell application "iTerm2"
            activate
            repeat with w in windows
                if (id of w as text) is "\(windowID)" then
                    select w
                    set current tab of w to item \(tabIndex + 1) of tabs of w
                    return true
                end if
            end repeat
            return false
        end tell
        """

        let appleScript = NSAppleScript(source: script)
        var error: NSDictionary?
        appleScript?.executeAndReturnError(&error)
        if let error { print("[WindowFocuser] iTerm2 error: \(error)") }
    }

    // MARK: - Ghostty

    private func focusGhostty(windowID: String, tabIndex: Int) {
        let script = """
        tell application "Ghostty"
            repeat with w in windows
                if (id of w as text) is "\(windowID)" then
                    activate window w
                    select tab (tab \(tabIndex + 1) of w)
                    return true
                end if
            end repeat
            return false
        end tell
        """

        let appleScript = NSAppleScript(source: script)
        var error: NSDictionary?
        appleScript?.executeAndReturnError(&error)
        if let error { print("[WindowFocuser] Ghostty error: \(error)") }
    }

    // MARK: - Generic

    private func focusGenericApp(bundleIdentifier: String) {
        guard let app = NSRunningApplication.runningApplications(
            withBundleIdentifier: bundleIdentifier
        ).first else { return }

        app.activate()
    }
}
