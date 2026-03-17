import AppKit
import SwiftUI

/// A floating, borderless panel styled like a command palette (Raycast/Spotlight).
/// Appears centered on the active screen, dismisses on Escape or focus loss.
final class CommandPaletteWindow {
    private var panel: NSPanel?
    private let appState: AppState
    private let summaryManager: SummaryManager
    private let sessionStore: SessionStore
    private let hookServer: ClaudeHookServer
    private let updateChecker: UpdateChecker

    var isVisible: Bool { panel?.isVisible ?? false }

    init(appState: AppState, summaryManager: SummaryManager, sessionStore: SessionStore,
         hookServer: ClaudeHookServer, updateChecker: UpdateChecker) {
        self.appState = appState
        self.summaryManager = summaryManager
        self.sessionStore = sessionStore
        self.hookServer = hookServer
        self.updateChecker = updateChecker
    }

    func toggle() {
        if isVisible {
            hide()
        } else {
            show()
        }
    }

    func show() {
        if let existing = panel, existing.isVisible {
            existing.makeKeyAndOrderFront(nil)
            return
        }

        // Snapshot items once at show time — immune to background refreshes
        let items = buildPaletteItems()

        let contentView = CommandPaletteView(
            items: items,
            onDismiss: { [weak self] in self?.hide() },
            onSelect: { [weak self] item in self?.selectItem(item) }
        )

        let hosting = NSHostingController(rootView: contentView)
        hosting.sizingOptions = .preferredContentSize

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 400),
            styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.contentViewController = hosting
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .utilityWindow

        // Force layout so the panel has the real SwiftUI content size
        hosting.view.layoutSubtreeIfNeeded()
        let fittingSize = hosting.view.fittingSize
        panel.setContentSize(fittingSize)
        panel.center()

        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        self.panel = panel
    }

    func hide() {
        panel?.orderOut(nil)
    }

    private func selectItem(_ item: PaletteItem) {
        switch item.kind {
        case .active(let group, let tab):
            WindowFocuser.shared.focus(group: group, tab: tab)
        case .saved(let session):
            if let (group, tab) = findActiveTab(for: session) {
                WindowFocuser.shared.focus(group: group, tab: tab)
            } else {
                sessionStore.restore(session)
            }
        }
    }

    private func findActiveTab(for session: SavedSession) -> (TerminalGroup, TerminalTab)? {
        guard let sid = session.claudeSessionID else { return nil }
        for group in appState.terminalGroups {
            for tab in group.tabs {
                if sessionStore.cachedClaudeSessionID(for: tab.id) == sid {
                    return (group, tab)
                }
            }
        }
        return nil
    }

    private func buildPaletteItems() -> [PaletteItem] {
        var items: [PaletteItem] = []
        let savedIDs = sessionStore.savedTabIDs

        for group in appState.sortedGroups {
            for tab in group.tabs where !savedIDs.contains(tab.id) {
                let summary = summaryManager.summary(for: tab.id)
                let cwd = sessionStore.cachedDirectory(for: tab.id)
                let cachedSID = sessionStore.cachedClaudeSessionID(for: tab.id)
                let claudeState: ClaudeState? = cachedSID.flatMap { hookServer.sessions[$0]?.state }
                items.append(PaletteItem(
                    id: tab.id,
                    kind: .active(group: group, tab: tab),
                    title: summary ?? tab.title,
                    subtitle: cwd.map { shortenPath($0) },
                    claudeState: claudeState,
                    tag: claudeState != nil ? "claude" : tab.sessionTag
                ))
            }
        }

        for session in sessionStore.savedSessions {
            items.append(PaletteItem(
                id: session.id,
                kind: .saved(session: session),
                title: session.summary,
                subtitle: session.workingDirectory.map { shortenPath($0) },
                claudeState: nil,
                tag: session.effectiveTag
            ))
        }

        return items
    }

    private func shortenPath(_ path: String) -> String {
        path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")
    }
}
