import AppKit
import Foundation

/// Scans Ghostty windows and tabs via AppleScript (requires Ghostty 1.3+)
final class GhosttyAdapter {

    private static let delimiter = "|||"
    private let processResolver = ProcessResolver()
    private var hasLoggedPermissionError = false

    func scan() -> [TerminalGroup] {
        guard isRunning() else { return [] }

        let checkScript = "tell application \"Ghostty\" to count windows"
        guard let countStr = runAppleScript(checkScript),
              let count = Int(countStr), count > 0 else {
            if !hasLoggedPermissionError {
                hasLoggedPermissionError = true
                print("[GhosttyAdapter] Cannot access Ghostty — check Automation permission or AppleScript support (requires Ghostty 1.3+)")
            }
            return []
        }
        hasLoggedPermissionError = false

        let script = """
        tell application "Ghostty"
            set output to ""
            set lf to (ASCII character 10)
            repeat with w in windows
                set winID to (id of w as text)
                set winName to name of w
                set tabIdx to 0
                repeat with t in tabs of w
                    set tabIdx to tabIdx + 1
                    set term to focused terminal of t
                    set termName to name of term
                    set termDir to working directory of term
                    set output to output & winID & "|||" & winName & "|||" & tabIdx & "|||" & termName & "|||" & termDir & lf
                end repeat
            end repeat
            return output
        end tell
        """

        guard let result = runAppleScript(script) else { return [] }

        // Collect Ghostty TTYs upfront for tab matching
        let ttyEntries = resolveGhosttyTTYs()
        return parseResult(result, ttyEntries: ttyEntries)
    }

    private func isRunning() -> Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == TerminalApp.ghostty.bundleIdentifier
        }
    }

    // MARK: - TTY Resolution

    private struct TTYEntry {
        let tty: String
        let cwd: String
        let pid: Int
    }

    /// Find all TTYs owned by Ghostty via process tree.
    /// Sorted by PID (creation order) for stable positional matching.
    private func resolveGhosttyTTYs() -> [TTYEntry] {
        guard let ghosttyPID = findGhosttyPID() else { return [] }

        // Find direct children of Ghostty with a TTY
        guard let childOutput = shell("ps -eo pid,ppid,tty | awk '$2 == \(ghosttyPID) && $3 != \"??\"'") else {
            return []
        }

        var entries: [TTYEntry] = []
        var pids: [String] = []

        for line in childOutput.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard parts.count >= 3 else { continue }
            pids.append(parts[0])
            entries.append(TTYEntry(tty: "/dev/" + parts[2], cwd: "", pid: Int(parts[0]) ?? 0))
        }

        guard !entries.isEmpty else { return [] }

        // Find shell children and batch-resolve their CWDs
        let pidList = pids.joined(separator: ",")
        guard let shellOutput = shell("ps -eo pid,ppid,tty,comm | awk 'BEGIN{split(\"\(pidList)\",a,\",\"); for(i in a) p[a[i]]=1} $2 in p && $4 ~ /(zsh|bash|fish)$/'") else {
            return entries.sorted { $0.pid < $1.pid }
        }

        var ttyToShellPID: [String: String] = [:]
        for line in shellOutput.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard parts.count >= 3 else { continue }
            ttyToShellPID["/dev/" + parts[2]] = parts[0]
        }

        let shellPIDs = ttyToShellPID.values.joined(separator: ",")
        var pidToCWD: [String: String] = [:]
        if !shellPIDs.isEmpty,
           let lsofOutput = shell("lsof -a -d cwd -p \(shellPIDs) -Fpn 2>/dev/null") {
            var currentPID: String?
            for line in lsofOutput.components(separatedBy: "\n") {
                if line.hasPrefix("p") {
                    currentPID = String(line.dropFirst())
                } else if line.hasPrefix("n"), let pid = currentPID {
                    pidToCWD[pid] = String(line.dropFirst())
                }
            }
        }

        entries = entries.map { entry in
            if let shellPID = ttyToShellPID[entry.tty],
               let cwd = pidToCWD[shellPID] {
                return TTYEntry(tty: entry.tty, cwd: cwd, pid: entry.pid)
            }
            return entry
        }

        return entries.sorted { $0.pid < $1.pid }
    }

    private func findGhosttyPID() -> Int? {
        guard let output = shell("pgrep -x ghostty")?.trimmingCharacters(in: .whitespacesAndNewlines),
              let pid = Int(output.components(separatedBy: "\n").first ?? "") else {
            return nil
        }
        return pid
    }

    // MARK: - Parsing

    private func parseResult(_ raw: String, ttyEntries: [TTYEntry]) -> [TerminalGroup] {
        var windowMap: [String: TerminalGroup] = [:]
        var windowOrder: [String] = []
        let d = Self.delimiter
        var claimed = Set<Int>()

        for line in raw.components(separatedBy: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            let parts = line.components(separatedBy: d)
            guard parts.count >= 5 else { continue }

            let winID = parts[0].trimmingCharacters(in: .whitespaces)
            let winName = parts[1].trimmingCharacters(in: .whitespaces)
            let tabIndex = Int(parts[2].trimmingCharacters(in: .whitespaces)) ?? 1
            let termName = parts[3].trimmingCharacters(in: .whitespaces)
            let termDir = parts[4].trimmingCharacters(in: .whitespaces)

            // Greedy 1:1 match: first unclaimed TTY entry with matching CWD
            var matchedTTY: String? = nil
            for (i, entry) in ttyEntries.enumerated() where !claimed.contains(i) {
                if entry.cwd == termDir {
                    matchedTTY = entry.tty
                    claimed.insert(i)
                    break
                }
            }

            let processes = matchedTTY.map { processResolver.allProcessNames(tty: $0) } ?? []
            let status = determineStatus(processes: processes)
            let title = termName.isEmpty ? simplifyTitle(winName) : termName

            let ttyID = matchedTTY.map { $0.replacingOccurrences(of: "/dev/", with: "") } ?? "tab\(tabIndex)"
            let tab = TerminalTab(
                id: "ghostty-\(winID)-\(ttyID)",
                title: title,
                status: status,
                tty: matchedTTY,
                tabIndex: tabIndex - 1,
                processes: processes
            )

            let key = "ghostty-\(winID)"
            if windowMap[key] == nil {
                windowMap[key] = TerminalGroup(
                    id: key,
                    app: .ghostty,
                    windowTitle: simplifyTitle(winName),
                    windowID: winID,
                    tabs: [tab]
                )
                windowOrder.append(key)
            } else {
                windowMap[key]?.tabs.append(tab)
            }
        }

        return windowOrder.compactMap { windowMap[$0] }
    }

    private func determineStatus(processes: [String]) -> TerminalStatus {
        let hasClaude = processes.contains { $0.contains("claude") }
        let shellProcesses = Set(["login", "-zsh", "zsh", "-bash", "bash", "fish", "-fish"])
        let nonShellProcesses = processes.filter { !shellProcesses.contains($0) && !$0.isEmpty }

        if hasClaude && nonShellProcesses.filter({ !$0.contains("claude") }).isEmpty {
            return .actionRequired
        }
        if nonShellProcesses.isEmpty {
            return .idle
        }
        return .running
    }

    private func simplifyTitle(_ title: String) -> String {
        var simplified = title
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        simplified = simplified.replacingOccurrences(of: home, with: "~")
        return simplified.isEmpty ? "Ghostty" : simplified
    }

    // MARK: - Helpers

    private func runAppleScript(_ source: String) -> String? {
        let script = NSAppleScript(source: source)
        var error: NSDictionary?
        let result = script?.executeAndReturnError(&error)
        if let error {
            print("[GhosttyAdapter] AppleScript error: \(error)")
            return nil
        }
        return result?.stringValue
    }

    private func shell(_ command: String) -> String? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)
    }
}
