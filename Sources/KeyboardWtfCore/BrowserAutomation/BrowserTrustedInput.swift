import AppKit
import ApplicationServices
import Foundation

/// Trusted keyboard injection for Chrome when DOM paste is insufficient
/// (rich editors such as Google Docs, contenteditable surfaces, etc.).
///
/// `paste(text:)` may briefly foreground Google Chrome so Cmd+V lands in the
/// controlled editor. That focus steal is intentional and acceptable for
/// destination-editor workflows; callers should treat it as a short interruption.
public enum BrowserTrustedInput {
    private static let chromeBundleIdentifiers: Set<String> = [
        "com.google.Chrome",
        "com.google.Chrome.canary",
        "com.google.Chrome.beta",
        "com.google.Chrome.dev"
    ]

    /// Writes `text` to the pasteboard, briefly activates Chrome if needed,
    /// posts Cmd+V via `CGEvent`, then restores the previous pasteboard contents.
    @MainActor
    public static func paste(text: String) async throws {
        let trimmed = text
        guard !trimmed.isEmpty else {
            throw BrowserTrustedInputError.emptyText
        }
        guard AXIsProcessTrusted() else {
            throw BrowserTrustedInputError.accessibilityDenied
        }

        let pasteboard = NSPasteboard.general
        let priorItems = pasteboard.pasteboardItems?.compactMap { item -> NSPasteboardItem? in
            let copy = NSPasteboardItem()
            var wrote = false
            for type in item.types {
                if let data = item.data(forType: type) {
                    copy.setData(data, forType: type)
                    wrote = true
                }
            }
            return wrote ? copy : nil
        }

        pasteboard.clearContents()
        guard pasteboard.setString(trimmed, forType: .string) else {
            restorePasteboard(pasteboard, items: priorItems)
            throw BrowserTrustedInputError.clipboardWriteFailed
        }

        defer { restorePasteboard(pasteboard, items: priorItems) }

        let previousFront = NSWorkspace.shared.frontmostApplication
        let activated = activateChromeIfNeeded()
        if activated {
            try await Task.sleep(nanoseconds: 120_000_000)
        }

        postCommandV()
        try await Task.sleep(nanoseconds: 180_000_000)

        // Best-effort restore of the previous frontmost app when we stole focus.
        if activated, let previousFront, !isChrome(previousFront) {
            previousFront.activate(options: [.activateIgnoringOtherApps])
        }
    }

    // MARK: - Private

    @discardableResult
    private static func activateChromeIfNeeded() -> Bool {
        let front = NSWorkspace.shared.frontmostApplication
        if let front, isChrome(front) {
            return false
        }
        let chrome = NSWorkspace.shared.runningApplications.first { isChrome($0) }
        guard let chrome else {
            return false
        }
        return chrome.activate(options: [.activateIgnoringOtherApps])
    }

    private static func isChrome(_ app: NSRunningApplication) -> Bool {
        guard let bundle = app.bundleIdentifier else { return false }
        return chromeBundleIdentifiers.contains(bundle)
    }

    private static func postCommandV() {
        let source = CGEventSource(stateID: .combinedSessionState)
        // 'v' key code on US keyboards.
        let keyCode: CGKeyCode = 9
        let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }

    private static func restorePasteboard(_ pasteboard: NSPasteboard, items: [NSPasteboardItem]?) {
        pasteboard.clearContents()
        if let items, !items.isEmpty {
            pasteboard.writeObjects(items)
        }
    }
}

public enum BrowserTrustedInputError: Error, LocalizedError, Sendable {
    case emptyText
    case accessibilityDenied
    case clipboardWriteFailed

    public var errorDescription: String? {
        switch self {
        case .emptyText:
            return "Trusted paste requires non-empty text."
        case .accessibilityDenied:
            return "Accessibility permission is required for trusted Chrome paste."
        case .clipboardWriteFailed:
            return "The clipboard could not be prepared for trusted paste."
        }
    }
}
