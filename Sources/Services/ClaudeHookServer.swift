import Foundation
import Network

/// Lightweight HTTP server that receives Claude Code hook events.
/// Uses command hooks via an emit script that captures the TTY from the shell context,
/// giving us a reliable 1:1 mapping between Claude sessions and terminal tabs.
final class ClaudeHookServer: ObservableObject {
    private var listener: NWListener?
    private let port: UInt16
    private let queue = DispatchQueue(label: "com.command.claude-hooks", qos: .utility)

    /// Active Claude Code sessions: session_id -> ClaudeSession
    /// Access from main thread only; background work uses pendingSessions + lock
    @Published private(set) var sessions: [String: ClaudeSession] = [:]
    private var pendingSessions: [String: ClaudeSession] = [:]
    private let lock = NSLock()

    /// Path where the emit script is installed
    private var emitScriptPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/command-emit.sh").path
    }

    init(port: UInt16 = 19220) {
        self.port = port
    }

    // MARK: - Hook Auto-Configuration

    /// Install command hooks and the emit script into ~/.claude/
    func ensureHooksConfigured() {
        installEmitScript()

        let home = FileManager.default.homeDirectoryForCurrentUser
        let settingsURL = home.appendingPathComponent(".claude/settings.json")

        var root: [String: Any]
        if FileManager.default.fileExists(atPath: settingsURL.path) {
            guard let data = try? Data(contentsOf: settingsURL),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                print("[ClaudeHookServer] Warning: ~/.claude/settings.json exists but could not be parsed, skipping hook configuration")
                return
            }
            root = json
        } else {
            let claudeDir = home.appendingPathComponent(".claude")
            try? FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
            root = [:]
        }

        var hooks = root["hooks"] as? [String: Any] ?? [:]
        let requiredEvents = ["SessionStart", "SessionEnd", "Stop", "Notification", "PreToolUse"]
        var changed = false

        // Remove legacy HTTP hooks pointing to our URL
        let hookURL = "http://localhost:\(port)/claude-event"
        for event in requiredEvents {
            var entries = hooks[event] as? [[String: Any]] ?? []
            let beforeCount = entries.count
            entries.removeAll { entry in
                guard let entryHooks = entry["hooks"] as? [[String: Any]] else { return false }
                return entryHooks.contains {
                    ($0["url"] as? String) == hookURL ||
                    ($0["command"] as? String)?.contains(hookURL) == true
                }
            }
            if entries.count != beforeCount {
                hooks[event] = entries
                changed = true
            }
        }

        // Install command hooks via emit script
        let commandHook: [String: Any] = [
            "type": "command",
            "command": "\(emitScriptPath) \(port)"
        ]

        for event in requiredEvents {
            var entries = hooks[event] as? [[String: Any]] ?? []
            let alreadyPresent = entries.contains { entry in
                guard let entryHooks = entry["hooks"] as? [[String: Any]] else { return false }
                return entryHooks.contains { ($0["command"] as? String)?.contains("command-emit.sh") == true }
            }
            if !alreadyPresent {
                entries.append(["hooks": [commandHook]])
                hooks[event] = entries
                changed = true
            }
        }

        if changed {
            root["hooks"] = hooks
            if let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: settingsURL, options: .atomic)
                print("[ClaudeHookServer] Auto-configured command hooks in ~/.claude/settings.json")
            }
        }
    }

    /// Remove our hooks and emit script from ~/.claude/
    func removeHooksConfiguration() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let settingsURL = home.appendingPathComponent(".claude/settings.json")

        if FileManager.default.fileExists(atPath: settingsURL.path),
           let data = try? Data(contentsOf: settingsURL),
           var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {

            var hooks = root["hooks"] as? [String: Any] ?? [:]
            let requiredEvents = ["SessionStart", "SessionEnd", "Stop", "Notification", "PreToolUse"]
            var changed = false

            for event in requiredEvents {
                var entries = hooks[event] as? [[String: Any]] ?? []
                let beforeCount = entries.count
                entries.removeAll { entry in
                    guard let entryHooks = entry["hooks"] as? [[String: Any]] else { return false }
                    return entryHooks.contains { ($0["command"] as? String)?.contains("command-emit.sh") == true }
                }
                if entries.count != beforeCount {
                    hooks[event] = entries.isEmpty ? nil : entries
                    changed = true
                }
            }

            if hooks.values.allSatisfy({ ($0 as? [Any])?.isEmpty ?? true }) {
                root.removeValue(forKey: "hooks")
                changed = true
            } else if changed {
                root["hooks"] = hooks
            }

            if changed {
                if let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) {
                    try? data.write(to: settingsURL, options: .atomic)
                    print("[ClaudeHookServer] Removed hooks from ~/.claude/settings.json")
                }
            }
        }

        // Remove the emit script
        try? FileManager.default.removeItem(atPath: emitScriptPath)
    }

    /// Install the emit script to ~/.claude/command-emit.sh
    private func installEmitScript() {
        let claudeDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        try? FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)

        // The emit script is bundled in the source; write it to disk
        let script = """
        #!/usr/bin/env bash
        # Command hook emitter — captures TTY and forwards Claude Code hook events.
        PORT="$1"
        [ -z "$PORT" ] && exit 0
        PAYLOAD="$(cat)"
        TTY_DEVICE="$(tty 2>/dev/null || echo unknown)"
        curl -s -o /dev/null \\
          -X POST "http://127.0.0.1:${PORT}/claude-event" \\
          -H 'Content-Type: application/json' \\
          -H "X-Command-TTY: ${TTY_DEVICE}" \\
          -d "$PAYLOAD" \\
          --connect-timeout 2 \\
          2>/dev/null || true
        exit 0
        """

        let dest = URL(fileURLWithPath: emitScriptPath)
        try? script.write(to: dest, atomically: true, encoding: .utf8)
        // Make executable
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: emitScriptPath)
    }

    // MARK: - Lifecycle

    func start() {
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = NWEndpoint.hostPort(
                host: NWEndpoint.Host("127.0.0.1"),
                port: NWEndpoint.Port(rawValue: port)!
            )
            listener = try NWListener(using: params)
        } catch {
            print("[ClaudeHookServer] Failed to create listener: \(error)")
            return
        }

        listener?.stateUpdateHandler = { state in
            switch state {
            case .ready:
                Log.info("Listening on port \(self.port)", category: "hooks")
            case .failed(let error):
                Log.error("Listener failed: \(error)", category: "hooks")
            default:
                break
            }
        }

        listener?.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }

        listener?.start(queue: queue)
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    // MARK: - Connection Handling

    private static let maxRequestSize = 1_048_576  // 1 MB

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        var accumulated = Data()

        func receiveMore() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
                if let data { accumulated.append(data) }

                if accumulated.count > ClaudeHookServer.maxRequestSize {
                    print("[ClaudeHookServer] Request exceeded \(ClaudeHookServer.maxRequestSize) bytes, dropping connection")
                    connection.cancel()
                    return
                }

                if isComplete || error != nil {
                    self?.processHTTPRequest(accumulated)
                    let response = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
                    connection.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in
                        connection.cancel()
                    })
                } else if let request = String(data: accumulated, encoding: .utf8),
                          self?.isHTTPRequestComplete(request) == true {
                    self?.processHTTPRequest(accumulated)
                    let response = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
                    connection.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in
                        connection.cancel()
                    })
                } else {
                    receiveMore()
                }
            }
        }
        receiveMore()
    }

    private func isHTTPRequestComplete(_ request: String) -> Bool {
        guard let headerEnd = request.range(of: "\r\n\r\n") else { return false }
        let headers = String(request[..<headerEnd.lowerBound]).lowercased()
        if let clRange = headers.range(of: "content-length: ") {
            let clStart = headers[clRange.upperBound...]
            if let clEnd = clStart.firstIndex(of: "\r") ?? clStart.firstIndex(of: "\n"),
               let contentLength = Int(clStart[..<clEnd]) {
                let body = request[headerEnd.upperBound...]
                return body.utf8.count >= contentLength
            }
        }
        return true
    }

    private func processHTTPRequest(_ data: Data) {
        guard let request = String(data: data, encoding: .utf8) else {
            Log.error("processHTTPRequest: could not decode data as UTF-8", category: "hooks")
            return
        }

        // Extract X-Command-TTY header
        var tty: String? = nil
        let headerSection: String
        let body: String
        if let range = request.range(of: "\r\n\r\n") {
            headerSection = String(request[..<range.lowerBound])
            body = String(request[range.upperBound...])
        } else {
            headerSection = ""
            body = request
        }

        // Case-insensitive header search
        for line in headerSection.components(separatedBy: "\r\n") {
            if line.lowercased().hasPrefix("x-command-tty:") {
                let value = String(line.dropFirst("x-command-tty:".count)).trimmingCharacters(in: .whitespaces)
                if !value.isEmpty && value != "unknown" {
                    tty = value
                }
                break
            }
        }

        processEvent(body, tty: tty)
    }

    // MARK: - Event Processing

    /// Process a hook event JSON string. Internal for testability.
    func processEvent(_ jsonString: String, tty: String? = nil) {
        guard let data = jsonString.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            Log.error("processEvent: failed to parse JSON", category: "hooks")
            return
        }

        let sessionID = json["session_id"] as? String ?? "unknown"
        let eventName = json["hook_event_name"] as? String ?? ""
        let cwd = json["cwd"] as? String ?? ""

        Log.info("event: \(eventName) session=\(sessionID.prefix(8)) tty=\(tty ?? "?") cwd=\(cwd.components(separatedBy: "/").suffix(2).joined(separator: "/"))", category: "hooks")

        lock.lock()

        var session = pendingSessions[sessionID] ?? ClaudeSession(
            sessionID: sessionID, cwd: cwd, state: .working
        )

        switch eventName {
        case "Stop":
            session.state = .waitingForUser
            session.lastEvent = "Finished responding"

        case "Notification":
            if let notificationType = json["notification_type"] as? String {
                switch notificationType {
                case "idle_prompt":
                    session.state = .waitingForUser
                    session.lastEvent = "Waiting for input"
                case "permission_prompt":
                    session.state = .needsPermission
                    session.lastEvent = "Needs permission"
                default:
                    break
                }
            }

        case "PreToolUse":
            session.state = .working
            if let toolName = json["tool_name"] as? String {
                session.lastEvent = "Using \(toolName)"
            }

        case "SessionStart":
            session.state = .working
            session.lastEvent = "Session started"

        case "SessionEnd":
            pendingSessions.removeValue(forKey: sessionID)
            let snapshot = pendingSessions
            lock.unlock()
            DispatchQueue.main.async { self.sessions = snapshot }
            return

        default:
            lock.unlock()
            return
        }

        session.cwd = cwd
        session.lastUpdated = Date()
        session.isFileDiscovered = false
        // Set TTY from the emit script header (only on first event, don't overwrite with nil)
        if let tty { session.tty = tty }
        pendingSessions[sessionID] = session
        let snapshot = pendingSessions
        lock.unlock()

        DispatchQueue.main.async { self.sessions = snapshot }
    }

    // MARK: - Discover Existing Sessions

    /// On startup, detect already-running Claude CLI processes and register them
    func discoverExistingSessions() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            guard let psOutput = self.shell("ps -eo pid,args | grep -E '\\bclaude\\b' | grep -v grep | grep -v Claude.app") else { return }

            var discovered: [(sessionID: String, cwd: String, tty: String?)] = []

            for line in psOutput.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                let parts = trimmed.split(separator: " ", maxSplits: 1)
                guard let pid = parts.first.flatMap({ Int($0) }) else { continue }

                // Get CWD via lsof
                guard let cwd = self.shell("lsof -a -d cwd -p \(pid) -Fn 2>/dev/null | grep '^n/' | head -1 | sed 's/^n//'")?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !cwd.isEmpty else { continue }

                // Get TTY of the claude process
                let tty = self.shell("ps -o tty= -p \(pid)")?.trimmingCharacters(in: .whitespacesAndNewlines)
                let fullTTY = tty.flatMap { $0.isEmpty || $0 == "??" ? nil : "/dev/\($0)" }

                let encodedPath = cwd.replacingOccurrences(of: "/", with: "-")
                let projectDir = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent(".claude/projects/\(encodedPath)")

                guard let contents = try? FileManager.default.contentsOfDirectory(
                    at: projectDir, includingPropertiesForKeys: [.contentModificationDateKey]
                ) else { continue }

                let jsonlFiles = contents.filter { $0.pathExtension == "jsonl" }
                let sorted = jsonlFiles.compactMap { url -> (URL, Date)? in
                    guard let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return nil }
                    return (url, date)
                }.sorted { $0.1 > $1.1 }

                guard let mostRecent = sorted.first,
                      Date().timeIntervalSince(mostRecent.1) < 1800 else { continue }

                let sessionID = mostRecent.0.deletingPathExtension().lastPathComponent
                discovered.append((sessionID: sessionID, cwd: cwd, tty: fullTTY))
            }

            guard !discovered.isEmpty else { return }

            self.lock.lock()
            for entry in discovered {
                if self.pendingSessions[entry.sessionID] == nil {
                    self.pendingSessions[entry.sessionID] = ClaudeSession(
                        sessionID: entry.sessionID,
                        cwd: entry.cwd,
                        state: .waitingForUser,
                        tty: entry.tty,
                        isFileDiscovered: true
                    )
                }
            }
            let snapshot = self.pendingSessions
            self.lock.unlock()

            DispatchQueue.main.async { self.sessions = snapshot }
            print("[ClaudeHookServer] Discovered \(discovered.count) existing session(s)")
        }
    }

    private func shell(_ command: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", command]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Query

    private func normalizePath(_ path: String) -> String {
        var p = path
        while p.hasSuffix("/") && p.count > 1 { p.removeLast() }
        if p == "/tmp" || p.hasPrefix("/tmp/") {
            p = "/private" + p
        }
        return p
    }

    /// Find session by TTY — the primary, reliable matching method
    func session(forTTY tty: String) -> ClaudeSession? {
        sessions.values.first { $0.tty == tty }
    }

    /// Find session ID by TTY
    func sessionID(forTTY tty: String) -> String? {
        session(forTTY: tty)?.sessionID
    }

    /// Find session by CWD (fallback when TTY is unavailable)
    func sessionID(forCwd cwd: String, excluding: Set<String> = []) -> String? {
        let normalized = normalizePath(cwd)
        return sessions.values
            .filter { normalizePath($0.cwd) == normalized && !excluding.contains($0.sessionID) && !$0.isFileDiscovered }
            .sorted { $0.lastUpdated > $1.lastUpdated }
            .first?.sessionID
    }

    /// Find Claude session for a given working directory (most recent if multiple)
    func session(forCwd cwd: String) -> ClaudeSession? {
        let normalized = normalizePath(cwd)
        return sessions.values
            .filter { normalizePath($0.cwd) == normalized }
            .sorted { $0.lastUpdated > $1.lastUpdated }
            .first
    }

    /// Remove a session (e.g., when the terminal that owned it closes)
    func removeSession(_ sessionID: String) {
        lock.lock()
        pendingSessions.removeValue(forKey: sessionID)
        let snapshot = pendingSessions
        lock.unlock()
        DispatchQueue.main.async { self.sessions = snapshot }
        Log.info("removeSession: \(sessionID.prefix(8)) (terminal closed)", category: "hooks")
    }

    /// Check if any session needs attention
    var hasActionRequired: Bool {
        sessions.values.contains {
            $0.state == .waitingForUser || $0.state == .needsPermission
        }
    }
}

// MARK: - Models

struct ClaudeSession {
    let sessionID: String
    var cwd: String
    var state: ClaudeState
    var lastEvent: String = ""
    var lastUpdated: Date = Date()
    /// The TTY device (e.g. "/dev/ttys003") captured by the emit script
    var tty: String? = nil
    /// True if this session was discovered via file-based scanning (not from a real hook event).
    var isFileDiscovered: Bool = false
}

enum ClaudeState: Equatable {
    case working
    case waitingForUser
    case needsPermission
}
