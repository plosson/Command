import SwiftUI

/// Command palette UI: search field at top, filtered list of terminal sessions below.
/// Arrow keys navigate, Enter selects, Escape dismisses.
struct CommandPaletteView: View {
    let items: [PaletteItem]
    let onDismiss: () -> Void
    let onSelect: (PaletteItem) -> Void

    @State private var searchText = ""
    @State private var selectedIndex = 0

    private var filteredItems: [PaletteItem] {
        if searchText.isEmpty { return items }
        let query = searchText.lowercased()
        return items.filter {
            $0.title.lowercased().contains(query)
            || ($0.subtitle?.lowercased().contains(query) ?? false)
            || $0.tag.lowercased().contains(query)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            searchField
            Divider()
            resultsList
        }
        .frame(width: 520)
        .fixedSize(horizontal: true, vertical: true)
        .background(
            VisualEffectView(material: .hudWindow, blendingMode: .behindWindow)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.3), radius: 20, y: 10)
        .background(paletteKeyHandler)
    }

    // MARK: - Search Field

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.tertiary)

            PaletteTextField(
                text: $searchText,
                onEscape: onDismiss,
                onArrowDown: { moveSelection(1) },
                onArrowUp: { moveSelection(-1) },
                onReturn: selectCurrent
            )
            .font(.system(size: 18, weight: .light))

            if !searchText.isEmpty {
                Button(action: { searchText = "" }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    // MARK: - Results List

    private var resultsList: some View {
        Group {
            let items = filteredItems
            if items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "terminal")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(.tertiary)
                    Text(searchText.isEmpty ? "No terminals open" : "No matches")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .frame(height: 100)
                .frame(maxWidth: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: 1) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                PaletteRowView(
                                    item: item,
                                    isSelected: selectedIndex == index,
                                    shortcutIndex: index < 9 ? index : nil
                                )
                                .id(item.id)
                                .contentShape(Rectangle())
                                .onTapGesture { selectItem(item) }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .frame(maxHeight: 340)
                    .onChange(of: selectedIndex) { _, newValue in
                        if newValue >= 0, newValue < items.count {
                            withAnimation(.linear(duration: 0.05)) {
                                proxy.scrollTo(items[newValue].id, anchor: nil)
                            }
                        }
                    }
                }
            }
        }
        .onChange(of: searchText) { _, _ in
            selectedIndex = 0
        }
    }

    // MARK: - Keyboard Navigation

    private var paletteKeyHandler: some View {
        PaletteKeyHandlerView(
            onEscape: onDismiss,
            onArrowDown: { moveSelection(1) },
            onArrowUp: { moveSelection(-1) },
            onReturn: selectCurrent,
            onCmdDigit: { digit in
                let index = digit - 1
                let items = filteredItems
                if index >= 0, index < items.count {
                    selectItem(items[index])
                }
            }
        )
        .frame(width: 0, height: 0)
    }

    private func moveSelection(_ delta: Int) {
        let count = filteredItems.count
        guard count > 0 else { return }
        selectedIndex = max(0, min(count - 1, selectedIndex + delta))
    }

    private func selectCurrent() {
        let items = filteredItems
        guard selectedIndex >= 0, selectedIndex < items.count else { return }
        selectItem(items[selectedIndex])
    }

    private func selectItem(_ item: PaletteItem) {
        onDismiss()
        onSelect(item)
    }
}

// MARK: - Data Model

struct PaletteItem: Identifiable {
    let id: String
    let kind: PaletteItemKind
    let title: String
    let subtitle: String?
    let claudeState: ClaudeState?
    let tag: String
}

enum PaletteItemKind {
    case active(group: TerminalGroup, tab: TerminalTab)
    case saved(session: SavedSession)
}

// MARK: - Row View

struct PaletteRowView: View {
    let item: PaletteItem
    let isSelected: Bool
    var shortcutIndex: Int? = nil

    var body: some View {
        HStack(spacing: 10) {
            StatusDotView(
                status: statusForItem,
                claudeState: item.claudeState,
                sessionTag: item.tag
            )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(item.title)
                        .font(.system(size: 14, weight: isSelected ? .medium : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if item.claudeState != nil {
                        SessionTagView(tag: "claude")
                    } else if item.tag != "term" {
                        SessionTagView(tag: item.tag)
                    }
                }

                if let subtitle = item.subtitle {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            if case .saved = item.kind {
                Image(systemName: "bookmark.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
            }

            if let idx = shortcutIndex {
                Text("⌘\(idx + 1)")
                    .font(.system(size: 11, design: .rounded))
                    .foregroundStyle(.quaternary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.15) : Color.clear)
        )
        .padding(.horizontal, 4)
    }

    private var statusForItem: TerminalStatus {
        switch item.kind {
        case .active(_, let tab): return tab.status
        case .saved: return .idle
        }
    }
}

// MARK: - NSTextField wrapper for palette (auto-focus + key interception)

struct PaletteTextField: NSViewRepresentable {
    @Binding var text: String
    var onEscape: () -> Void
    var onArrowDown: () -> Void
    var onArrowUp: () -> Void
    var onReturn: () -> Void

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 18, weight: .light)
        field.placeholderString = "Switch to..."
        field.delegate = context.coordinator
        // Auto-focus after a brief delay to ensure the window is key
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            field.window?.makeFirstResponder(field)
        }
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    class Coordinator: NSObject, NSTextFieldDelegate {
        let parent: PaletteTextField

        init(_ parent: PaletteTextField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onEscape()
                return true
            }
            if commandSelector == #selector(NSResponder.moveDown(_:)) {
                parent.onArrowDown()
                return true
            }
            if commandSelector == #selector(NSResponder.moveUp(_:)) {
                parent.onArrowUp()
                return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                parent.onReturn()
                return true
            }
            return false
        }
    }
}

// MARK: - Key handler for ⌘+digit when text field doesn't have focus

struct PaletteKeyHandlerView: NSViewRepresentable {
    var onEscape: () -> Void
    var onArrowDown: () -> Void
    var onArrowUp: () -> Void
    var onReturn: () -> Void
    var onCmdDigit: (Int) -> Void

    func makeNSView(context: Context) -> PaletteKeyView {
        let view = PaletteKeyView()
        view.onEscape = onEscape
        view.onArrowDown = onArrowDown
        view.onArrowUp = onArrowUp
        view.onReturn = onReturn
        view.onCmdDigit = onCmdDigit
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.modifierFlags.contains(.command),
               let chars = event.charactersIgnoringModifiers,
               let digit = Int(chars), digit >= 1, digit <= 9 {
                onCmdDigit(digit)
                return nil
            }
            return event
        }
        return view
    }

    func updateNSView(_ nsView: PaletteKeyView, context: Context) {
        nsView.onEscape = onEscape
        nsView.onArrowDown = onArrowDown
        nsView.onArrowUp = onArrowUp
        nsView.onReturn = onReturn
        nsView.onCmdDigit = onCmdDigit
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    class Coordinator {
        var monitor: Any?
        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }

    class PaletteKeyView: NSView {
        var onEscape: (() -> Void)?
        var onArrowDown: (() -> Void)?
        var onArrowUp: (() -> Void)?
        var onReturn: (() -> Void)?
        var onCmdDigit: ((Int) -> Void)?

        override var acceptsFirstResponder: Bool { true }

        override func keyDown(with event: NSEvent) {
            switch event.keyCode {
            case 53: onEscape?()
            case 125: onArrowDown?()
            case 126: onArrowUp?()
            case 36: onReturn?()
            default: super.keyDown(with: event)
            }
        }
    }
}

// MARK: - Visual Effect (vibrancy)

struct VisualEffectView: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}
