import AppKit
import Carbon

/// Registers a global hotkey triggered by double-tapping the left ⌘ key.
/// Uses CGEventTap to monitor flagsChanged events and detect two quick presses.
final class HotkeyManager {
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var onTrigger: (() -> Void)?

    // Double-tap detection state
    private var lastLeftCmdReleaseTime: TimeInterval = 0
    private var leftCmdDown = false

    // Maximum interval between two taps (seconds)
    private static let doubleTapInterval: TimeInterval = 0.3

    // Device-specific modifier mask (from IOKit/IOLLEvent.h)
    private static let leftCmdMask: UInt64 = 0x00000008  // NX_DEVICELCMDKEYMASK

    deinit {
        unregister()
    }

    /// Register double-tap left ⌘ as the global hotkey
    func register(onTrigger: @escaping () -> Void) {
        self.onTrigger = onTrigger

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: CGEventMask(1 << CGEventType.flagsChanged.rawValue),
            callback: { _, _, event, userInfo -> Unmanaged<CGEvent>? in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let manager = Unmanaged<HotkeyManager>.fromOpaque(userInfo).takeUnretainedValue()
                manager.handleFlagsChanged(event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: selfPtr
        ) else {
            print("[HotkeyManager] Failed to create event tap — check Accessibility permissions")
            return
        }

        self.eventTap = tap

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        self.runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    func unregister() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let source = runLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
            }
            eventTap = nil
            runLoopSource = nil
        }
    }

    private func handleFlagsChanged(_ event: CGEvent) {
        let flags = event.flags.rawValue
        let leftCmd = (flags & HotkeyManager.leftCmdMask) != 0

        if leftCmd && !leftCmdDown {
            // Left ⌘ pressed — check if this is the second tap
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastLeftCmdReleaseTime < HotkeyManager.doubleTapInterval {
                lastLeftCmdReleaseTime = 0  // Reset to prevent triple-tap re-trigger
                DispatchQueue.main.async { [weak self] in
                    self?.onTrigger?()
                }
            }
        } else if !leftCmd && leftCmdDown {
            // Left ⌘ released — record the time
            lastLeftCmdReleaseTime = ProcessInfo.processInfo.systemUptime
        }

        leftCmdDown = leftCmd
    }
}
