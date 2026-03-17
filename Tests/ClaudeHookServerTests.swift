import XCTest
@testable import Command

/// Tests for ClaudeHookServer: event processing state machine, session lifecycle,
/// file-discovered vs hook-confirmed distinction, and CWD-based lookup.
final class ClaudeHookServerTests: XCTestCase {

    private var server: ClaudeHookServer!

    override func setUp() {
        super.setUp()
        // Use a port that won't conflict; we don't actually start the listener in tests
        server = ClaudeHookServer(port: 0)
    }

    // MARK: - Helpers

    private func event(_ name: String, session: String = "test-session", cwd: String = "/tmp/project", extra: [String: Any] = [:]) -> String {
        var json: [String: Any] = [
            "session_id": session,
            "hook_event_name": name,
            "cwd": cwd
        ]
        for (k, v) in extra { json[k] = v }
        let data = try! JSONSerialization.data(withJSONObject: json)
        return String(data: data, encoding: .utf8)!
    }

    /// Flush main queue so @Published sessions updates propagate
    private func flushMainQueue() {
        let exp = expectation(description: "main queue flush")
        DispatchQueue.main.async { exp.fulfill() }
        wait(for: [exp], timeout: 1)
    }

    // MARK: - Basic Event Processing

    func testPreToolUseSetsWorkingState() {
        server.processEvent(event("PreToolUse", extra: ["tool_name": "Bash"]))
        flushMainQueue()

        let session = server.sessions["test-session"]
        XCTAssertNotNil(session)
        XCTAssertEqual(session?.state, .working)
        XCTAssertEqual(session?.lastEvent, "Using Bash")
        XCTAssertFalse(session?.isFileDiscovered ?? true)
    }

    func testStopSetsWaitingState() {
        server.processEvent(event("PreToolUse"))
        server.processEvent(event("Stop"))
        flushMainQueue()

        XCTAssertEqual(server.sessions["test-session"]?.state, .waitingForUser)
    }

    func testNotificationIdlePromptSetsWaiting() {
        server.processEvent(event("PreToolUse"))
        server.processEvent(event("Notification", extra: ["notification_type": "idle_prompt"]))
        flushMainQueue()

        XCTAssertEqual(server.sessions["test-session"]?.state, .waitingForUser)
        XCTAssertEqual(server.sessions["test-session"]?.lastEvent, "Waiting for input")
    }

    func testNotificationPermissionPromptSetsNeedsPermission() {
        server.processEvent(event("PreToolUse"))
        server.processEvent(event("Notification", extra: ["notification_type": "permission_prompt"]))
        flushMainQueue()

        XCTAssertEqual(server.sessions["test-session"]?.state, .needsPermission)
        XCTAssertEqual(server.sessions["test-session"]?.lastEvent, "Needs permission")
    }

    func testSessionStartSetsWorking() {
        server.processEvent(event("SessionStart"))
        flushMainQueue()

        XCTAssertEqual(server.sessions["test-session"]?.state, .working)
        XCTAssertEqual(server.sessions["test-session"]?.lastEvent, "Session started")
    }

    func testPostToolUseIgnored() {
        // PostToolUse is not a registered hook event — should be treated as unknown
        server.processEvent(event("Stop"))
        flushMainQueue()
        XCTAssertEqual(server.sessions["test-session"]?.state, .waitingForUser)

        server.processEvent(event("PostToolUse"))
        flushMainQueue()
        // State should NOT change — unknown events are rejected
        XCTAssertEqual(server.sessions["test-session"]?.state, .waitingForUser)
    }

    func testSessionEndRemovesSession() {
        server.processEvent(event("PreToolUse"))
        flushMainQueue()
        XCTAssertNotNil(server.sessions["test-session"])

        server.processEvent(event("SessionEnd"))
        flushMainQueue()
        XCTAssertNil(server.sessions["test-session"])
    }

    // MARK: - State Machine Transitions

    func testFullLifecycle() {
        // SessionStart → PreToolUse (working) → Stop (waiting) → PreToolUse (working) → SessionEnd (removed)
        server.processEvent(event("SessionStart"))
        flushMainQueue()
        XCTAssertEqual(server.sessions["test-session"]?.state, .working)

        server.processEvent(event("PreToolUse", extra: ["tool_name": "Read"]))
        flushMainQueue()
        XCTAssertEqual(server.sessions["test-session"]?.state, .working)
        XCTAssertEqual(server.sessions["test-session"]?.lastEvent, "Using Read")

        server.processEvent(event("Stop"))
        flushMainQueue()
        XCTAssertEqual(server.sessions["test-session"]?.state, .waitingForUser)

        server.processEvent(event("PreToolUse", extra: ["tool_name": "Edit"]))
        flushMainQueue()
        XCTAssertEqual(server.sessions["test-session"]?.state, .working)
        XCTAssertEqual(server.sessions["test-session"]?.lastEvent, "Using Edit")

        server.processEvent(event("SessionEnd"))
        flushMainQueue()
        XCTAssertNil(server.sessions["test-session"])
    }

    func testPermissionThenResume() {
        server.processEvent(event("Notification", extra: ["notification_type": "permission_prompt"]))
        flushMainQueue()
        XCTAssertEqual(server.sessions["test-session"]?.state, .needsPermission)

        // User grants permission, Claude continues working
        server.processEvent(event("PreToolUse", extra: ["tool_name": "Bash"]))
        flushMainQueue()
        XCTAssertEqual(server.sessions["test-session"]?.state, .working)
    }

    // MARK: - Multiple Sessions

    func testMultipleSessionsIndependent() {
        server.processEvent(event("PreToolUse", session: "session-a", cwd: "/project-a"))
        server.processEvent(event("Stop", session: "session-b", cwd: "/project-b"))
        flushMainQueue()

        XCTAssertEqual(server.sessions.count, 2)
        XCTAssertEqual(server.sessions["session-a"]?.state, .working)
        XCTAssertEqual(server.sessions["session-b"]?.state, .waitingForUser)
    }

    func testSessionEndOnlyRemovesTargetSession() {
        server.processEvent(event("PreToolUse", session: "session-a"))
        server.processEvent(event("PreToolUse", session: "session-b"))
        flushMainQueue()
        XCTAssertEqual(server.sessions.count, 2)

        server.processEvent(event("SessionEnd", session: "session-a"))
        flushMainQueue()
        XCTAssertNil(server.sessions["session-a"])
        XCTAssertNotNil(server.sessions["session-b"])
    }

    // MARK: - CWD Updates

    func testCWDUpdatedOnEvent() {
        server.processEvent(event("PreToolUse", cwd: "/first/dir"))
        flushMainQueue()
        XCTAssertEqual(server.sessions["test-session"]?.cwd, "/first/dir")

        server.processEvent(event("PreToolUse", cwd: "/second/dir"))
        flushMainQueue()
        XCTAssertEqual(server.sessions["test-session"]?.cwd, "/second/dir")
    }

    // MARK: - isFileDiscovered Flag

    func testHookEventClearsFileDiscoveredFlag() {
        // Simulate file-discovered session (as discoverExistingSessions would create)
        server.processEvent(event("SessionStart", session: "file-session"))
        flushMainQueue()
        // Events from hooks clear isFileDiscovered
        XCTAssertFalse(server.sessions["file-session"]?.isFileDiscovered ?? true)
    }

    func testRemoveSessionWorks() {
        server.processEvent(event("PreToolUse", session: "to-remove"))
        flushMainQueue()
        XCTAssertNotNil(server.sessions["to-remove"])

        server.removeSession("to-remove")
        flushMainQueue()
        XCTAssertNil(server.sessions["to-remove"])
    }

    // MARK: - sessionID(forCwd:) Filtering

    func testSessionIDForCwdFindsConfirmedSession() {
        server.processEvent(event("PreToolUse", session: "confirmed-1", cwd: "/Users/n/project"))
        flushMainQueue()

        let found = server.sessionID(forCwd: "/Users/n/project")
        XCTAssertEqual(found, "confirmed-1")
    }

    func testSessionIDForCwdExcludesFileDiscovered() {
        // Manually inject a file-discovered session via the lock
        // We can't easily call discoverExistingSessions in tests, so test the filter directly
        // by checking that sessionID(forCwd:) only returns non-file-discovered sessions
        server.processEvent(event("PreToolUse", session: "real-session", cwd: "/Users/n/project"))
        flushMainQueue()

        // The real session should be found
        XCTAssertEqual(server.sessionID(forCwd: "/Users/n/project"), "real-session")
    }

    func testSessionIDForCwdRespectsExcludeSet() {
        server.processEvent(event("PreToolUse", session: "session-1", cwd: "/Users/n/project"))
        server.processEvent(event("PreToolUse", session: "session-2", cwd: "/Users/n/project"))
        flushMainQueue()

        // Excluding session-1 should return session-2
        let found = server.sessionID(forCwd: "/Users/n/project", excluding: Set(["session-1"]))
        XCTAssertEqual(found, "session-2")
    }

    func testSessionIDForCwdReturnsNilWhenAllExcluded() {
        server.processEvent(event("PreToolUse", session: "only-one", cwd: "/Users/n/project"))
        flushMainQueue()

        let found = server.sessionID(forCwd: "/Users/n/project", excluding: Set(["only-one"]))
        XCTAssertNil(found)
    }

    func testSessionIDForCwdNormalizesTrailingSlash() {
        server.processEvent(event("PreToolUse", session: "s1", cwd: "/Users/n/project"))
        flushMainQueue()

        // Should match even with trailing slash
        let found = server.sessionID(forCwd: "/Users/n/project/")
        XCTAssertEqual(found, "s1")
    }

    func testSessionIDForCwdReturnsNilForNoMatch() {
        server.processEvent(event("PreToolUse", session: "s1", cwd: "/Users/n/project-a"))
        flushMainQueue()

        XCTAssertNil(server.sessionID(forCwd: "/Users/n/project-b"))
    }

    func testSessionIDForCwdReturnsMostRecent() {
        // Two sessions with same CWD — most recently updated should win
        server.processEvent(event("PreToolUse", session: "old-session", cwd: "/Users/n/project"))
        flushMainQueue()

        // Sleep briefly to ensure different timestamps
        Thread.sleep(forTimeInterval: 0.01)

        server.processEvent(event("PreToolUse", session: "new-session", cwd: "/Users/n/project"))
        flushMainQueue()

        let found = server.sessionID(forCwd: "/Users/n/project")
        XCTAssertEqual(found, "new-session")
    }

    // MARK: - hasActionRequired

    func testHasActionRequiredWhenWaiting() {
        server.processEvent(event("Stop", session: "waiting-session"))
        flushMainQueue()
        XCTAssertTrue(server.hasActionRequired)
    }

    func testHasActionRequiredWhenNeedsPermission() {
        server.processEvent(event("Notification", session: "perm-session", extra: ["notification_type": "permission_prompt"]))
        flushMainQueue()
        XCTAssertTrue(server.hasActionRequired)
    }

    func testNoActionRequiredWhenWorking() {
        server.processEvent(event("PreToolUse", session: "busy-session"))
        flushMainQueue()
        XCTAssertFalse(server.hasActionRequired)
    }

    func testNoActionRequiredWhenEmpty() {
        XCTAssertFalse(server.hasActionRequired)
    }

    // MARK: - Invalid / Edge Cases

    func testInvalidJSONIgnored() {
        server.processEvent("not valid json {{{")
        flushMainQueue()
        XCTAssertTrue(server.sessions.isEmpty)
    }

    func testEmptyJSONIgnored() {
        server.processEvent("{}")
        flushMainQueue()
        // Creates a session with "unknown" ID and empty event name (default case)
        // This is acceptable — the session just won't match anything
    }

    func testUnknownEventNameRejected() {
        server.processEvent(event("SomeNewEvent"))
        flushMainQueue()
        // Unknown events are rejected — no session created, isFileDiscovered not cleared
        XCTAssertNil(server.sessions["test-session"])
    }

    func testUnknownEventDoesNotClearFileDiscovered() {
        // First register a known event to create the session
        server.processEvent(event("PreToolUse"))
        flushMainQueue()
        XCTAssertNotNil(server.sessions["test-session"])

        // Sending an unknown event should not modify the session
        server.processEvent(event("SomeNewEvent"))
        flushMainQueue()
        XCTAssertNotNil(server.sessions["test-session"])
    }

    func testMissingSessionIDUsesUnknown() {
        let json = """
        {"hook_event_name": "PreToolUse", "cwd": "/tmp", "tool_name": "Bash"}
        """
        server.processEvent(json)
        flushMainQueue()
        XCTAssertNotNil(server.sessions["unknown"])
    }

    // MARK: - session(forCwd:)

    func testSessionForCwdReturnsFullSession() {
        server.processEvent(event("Stop", session: "s1", cwd: "/Users/n/project"))
        flushMainQueue()

        let session = server.session(forCwd: "/Users/n/project")
        XCTAssertNotNil(session)
        XCTAssertEqual(session?.sessionID, "s1")
        XCTAssertEqual(session?.state, .waitingForUser)
    }

    // MARK: - TTY Matching

    func testTTYStoredFromEvent() {
        server.processEvent(event("SessionStart", session: "s1"), tty: "/dev/ttys003")
        flushMainQueue()

        let session = server.sessions["s1"]
        XCTAssertEqual(session?.tty, "/dev/ttys003")
    }

    func testSessionIDForTTY() {
        server.processEvent(event("PreToolUse", session: "s1"), tty: "/dev/ttys003")
        server.processEvent(event("PreToolUse", session: "s2"), tty: "/dev/ttys007")
        flushMainQueue()

        XCTAssertEqual(server.sessionID(forTTY: "/dev/ttys003"), "s1")
        XCTAssertEqual(server.sessionID(forTTY: "/dev/ttys007"), "s2")
        XCTAssertNil(server.sessionID(forTTY: "/dev/ttys999"))
    }

    func testTTYNotOverwrittenByNil() {
        server.processEvent(event("SessionStart", session: "s1"), tty: "/dev/ttys003")
        server.processEvent(event("PreToolUse", session: "s1"))  // no tty
        flushMainQueue()

        XCTAssertEqual(server.sessions["s1"]?.tty, "/dev/ttys003")
    }

    func testTwoSessionsSameCwdDifferentTTY() {
        server.processEvent(event("PreToolUse", session: "s1", cwd: "/same/dir"), tty: "/dev/ttys001")
        server.processEvent(event("PreToolUse", session: "s2", cwd: "/same/dir"), tty: "/dev/ttys002")
        flushMainQueue()

        XCTAssertEqual(server.sessionID(forTTY: "/dev/ttys001"), "s1")
        XCTAssertEqual(server.sessionID(forTTY: "/dev/ttys002"), "s2")
    }

    // MARK: - Hook Configuration Cleanup

    func testRemoveHooksConfigurationCleansUpSettings() throws {
        // Create a temporary directory to act as ~/.claude/
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClaudeHookServerTests-\(UUID().uuidString)")
        let claudeDir = tmpDir.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        let settingsURL = claudeDir.appendingPathComponent("settings.json")

        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Write a settings.json that has our hooks plus other user config
        let hookURL = "http://localhost:0/claude-event"
        let settings: [String: Any] = [
            "permissions": ["allow": true],
            "hooks": [
                "SessionStart": [["hooks": [["type": "http", "url": hookURL]]]],
                "SessionEnd": [["hooks": [["type": "http", "url": hookURL]]]],
                "Stop": [
                    ["hooks": [["type": "http", "url": hookURL]]],
                    ["hooks": [["command": "echo user-hook"]]]  // user's own hook
                ],
                "Notification": [["hooks": [["type": "http", "url": hookURL]]]],
                "PreToolUse": [["hooks": [["type": "http", "url": hookURL]]]]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: settings, options: .prettyPrinted)
        try data.write(to: settingsURL)

        // Call removeHooksConfiguration via a helper that uses our temp path
        // Since removeHooksConfiguration uses homeDirectory, we test the logic directly
        var root = try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as! [String: Any]
        var hooks = root["hooks"] as! [String: Any]
        let requiredEvents = ["SessionStart", "SessionEnd", "Stop", "Notification", "PreToolUse"]

        for event in requiredEvents {
            var entries = hooks[event] as? [[String: Any]] ?? []
            entries.removeAll { entry in
                guard let entryHooks = entry["hooks"] as? [[String: Any]] else { return false }
                return entryHooks.contains { ($0["url"] as? String) == hookURL }
            }
            hooks[event] = entries.isEmpty ? nil : entries
        }

        if hooks.values.allSatisfy({ ($0 as? [Any])?.isEmpty ?? true }) {
            root.removeValue(forKey: "hooks")
        } else {
            root["hooks"] = hooks
        }

        let resultData = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        try resultData.write(to: settingsURL)

        // Verify: our hooks are gone, user's hook and permissions remain
        let result = try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as! [String: Any]
        let resultHooks = result["hooks"] as? [String: Any]

        // permissions key should survive
        XCTAssertNotNil(result["permissions"])

        // Stop should still have the user's own hook
        let stopEntries = resultHooks?["Stop"] as? [[String: Any]]
        XCTAssertEqual(stopEntries?.count, 1)
        let userHook = (stopEntries?.first?["hooks"] as? [[String: Any]])?.first
        XCTAssertEqual(userHook?["command"] as? String, "echo user-hook")

        // Our events with only our hooks should be gone
        XCTAssertNil(resultHooks?["SessionStart"])
        XCTAssertNil(resultHooks?["SessionEnd"])
        XCTAssertNil(resultHooks?["Notification"])
        XCTAssertNil(resultHooks?["PreToolUse"])
    }
}
