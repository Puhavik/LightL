import Foundation
import AppKit
import ApplicationServices
import Carbon

public struct CapturedSelection: Sendable {
    public let text: String
    public let bounds: CGRect?
    public let mouseLocation: CGPoint
    public let frontmostAppPID: pid_t?
    /// True when the text was read through the Accessibility API, so it can be re-read to detect selection changes.
    public let viaAccessibility: Bool
    /// True when the clipboard text looks like an editor's whole-line copy, which may mean nothing was selected.
    public var isAmbiguousLineCopy: Bool

    public func confirmingLineCopy() -> CapturedSelection {
        var copy = self
        copy.isAmbiguousLineCopy = false
        return copy
    }

    public init(text: String, bounds: CGRect?, mouseLocation: CGPoint, frontmostAppPID: pid_t? = nil, viaAccessibility: Bool = false, isAmbiguousLineCopy: Bool = false) {
        self.viaAccessibility = viaAccessibility
        self.isAmbiguousLineCopy = isAmbiguousLineCopy
        self.text = text
        self.bounds = bounds
        self.mouseLocation = mouseLocation
        self.frontmostAppPID = frontmostAppPID
    }
}

@MainActor
public final class TextCaptureService: Sendable {
    public static let shared = TextCaptureService()

    internal static var accessibilityOverrideForTesting: Bool? = nil
    internal static var pasteboardRestoreDelayForTesting: UInt64? = nil
    internal static var skipSimulatePasteForTesting: Bool = false
    internal static var forcePasteboardFallbackForTesting: Bool = false
    internal static var simulatePasteDelayForTesting: UInt64? = nil
    internal static var simulateCopyForTesting: (@MainActor () async -> Void)? = nil

    private var savedOriginalItems: [NSPasteboardItem]?
    private var currentRestoreTask: Task<Void, Never>?
    /// Pasteboard change count right after the replacement text was written; a different value means the user copied something since.
    private var restoreExpectedChangeCount: Int?
    /// User clipboard to put back if the target app answers a synthetic ⌘C only after the capture gave up waiting.
    private var pendingLateCopy: (baseline: Int, items: [NSPasteboardItem])?
    private var lateCopyTask: Task<Void, Never>?

    internal var savedOriginalItemsCountForTesting: Int? {
        savedOriginalItems?.count
    }

    internal var hasPendingRestoreTaskForTesting: Bool {
        currentRestoreTask != nil
    }

    internal func settleLateCopyForTesting() {
        settleLateCopy(NSPasteboard.general)
    }

    internal var hasPendingRestore: Bool {
        currentRestoreTask != nil || savedOriginalItems != nil
    }

    private init() {}

    public static func isAccessibilityGranted(prompt: Bool = false) -> Bool {
        if let override = accessibilityOverrideForTesting {
            return override
        }
        if prompt {
            let promptKey = "AXTrustedCheckOptionPrompt" as CFString
            let options = [promptKey: true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted()
    }

    public static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Captures the selected text from the frontmost application.
    /// First attempts via Accessibility API, falls back to simulated ⌘+C.
    public func captureSelection() async -> CapturedSelection? {
        guard Self.isAccessibilityGranted(prompt: false) else { return nil }

        let mouseLoc = NSEvent.mouseLocation
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier

        // 1. Try Accessibility API (direct process query for minimal latency)
        if let (axText, axBounds) = await getSelectionViaAccessibility(pid: frontmostPID), !axText.isEmpty {
            return CapturedSelection(text: axText, bounds: axBounds, mouseLocation: mouseLoc, frontmostAppPID: frontmostPID, viaAccessibility: true)
        }

        // 2. Fallback to synthetic Cmd+C
        if let clipboardText = await getSelectionViaClipboard(), !clipboardText.isEmpty {
            let bundleID = frontmostPID.flatMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
            let ambiguous = Self.copiesLineWhenSelectionEmpty(bundleID: bundleID) && Self.looksLikeEmptySelectionLineCopy(clipboardText)
            return CapturedSelection(text: clipboardText, bounds: nil, mouseLocation: mouseLoc, frontmostAppPID: frontmostPID, isAmbiguousLineCopy: ambiguous)
        }

        return nil
    }

    /// Replaces the currently selected text in the active app with `newText`.
    /// First attempts via direct Accessibility API (zero clipboard modification, native Undo).
    /// Falls back to simulated ⌘+V with asynchronous clipboard restoration.
    /// When `original` is given and was captured via Accessibility, the replacement is skipped (returns false)
    /// if the current selection no longer matches it, so unrelated text is never overwritten.
    public func replaceSelection(with newText: String, verifying original: CapturedSelection? = nil) async -> Bool {
        guard Self.isAccessibilityGranted(prompt: false) else {
            return false
        }

        if let original {
            // A whole-line copy may mean nothing was selected; pasting would insert text at the caret.
            if original.isAmbiguousLineCopy { return false }
            if original.viaAccessibility {
                let current = await getSelectionViaAccessibility(pid: NSWorkspace.shared.frontmostApplication?.processIdentifier)?.0
                if current != original.text { return false }
            } else if await getSelectionViaClipboard(timeout: 0.5) != original.text {
                return false
            }
        }

        // 1. Try direct Accessibility API replacement (0ms, zero clipboard touch, preserves native Undo)
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if !Self.forcePasteboardFallbackForTesting {
            if await Task.detached(priority: .userInitiated, operation: { Self.replaceSelectionViaAccessibility(newText: newText, pid: frontmostPID) }).value {
                return true
            }
            // A slow app can apply the Accessibility set after the check above gave up. If the verified selection
            // is gone, the text was already replaced: pasting now would insert it a second time.
            // A failed read proves nothing, so it still falls through to the paste.
            if let original, original.viaAccessibility,
               let now = await Task.detached(priority: .userInitiated, operation: { Self.readRawSelectedText(pid: frontmostPID) }).value,
               now != original.text {
                return true
            }
        }

        // 2. Fallback to synthetic Cmd+V via Pasteboard
        let pasteboard = NSPasteboard.general
        
        settleLateCopy(pasteboard)

        // Keep the pending backup while the pasteboard still holds our previous replacement text (it is intermediate);
        // if the user copied something since, that newer content is what must be restored.
        if savedOriginalItems == nil || pasteboard.changeCount != restoreExpectedChangeCount {
            savedOriginalItems = backupPasteboard(pasteboard)
        }

        // Stop the previous restore before touching the pasteboard: firing during the paste below it would see
        // a foreign change count and discard the backup, leaving the replacement text on the clipboard for good.
        currentRestoreTask?.cancel()
        currentRestoreTask = nil

        // Set new text to pasteboard with transient markers to prevent history pollution in clipboard managers
        pasteboard.clearContents()
        pasteboard.writeObjects([Self.makeTransientItem(text: newText)])

        let expectedChangeCount = pasteboard.changeCount
        restoreExpectedChangeCount = expectedChangeCount

        // Restore the pasteboard in the background, counting the delay from the moment the paste was posted
        // so slow apps still read the replacement text.
        let delay = Self.pasteboardRestoreDelayForTesting ?? 2_000_000_000
        func scheduleRestore() {
            currentRestoreTask?.cancel()
            currentRestoreTask = Task { @MainActor [expectedChangeCount] in
                try? await Task.sleep(nanoseconds: delay)
                guard !Task.isCancelled else { return }
                if pasteboard.changeCount == expectedChangeCount, let original = self.savedOriginalItems {
                    self.restorePasteboard(pasteboard, items: original)
                }
                self.savedOriginalItems = nil
                self.restoreExpectedChangeCount = nil
                self.currentRestoreTask = nil
            }
        }

        guard !Task.isCancelled else {
            scheduleRestore()
            return false
        }

        // Post simulated ⌘+V
        if !Self.skipSimulatePasteForTesting {
            await simulatePaste()
        } else if let pause = Self.simulatePasteDelayForTesting {
            try? await Task.sleep(nanoseconds: pause)
        }
        scheduleRestore()

        // The paste has been posted: a cancellation arriving now must not report a failure.
        return true
    }

    nonisolated private static func focusedElement(pid: pid_t?) -> AXUIElement? {
        let focusedAppElement: AXUIElement
        if let pid = pid {
            focusedAppElement = AXUIElementCreateApplication(pid)
        } else {
            let systemWide = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(systemWide, 0.25)
            var focusedAppValue: AnyObject?
            let appError = AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &focusedAppValue)
            guard appError == .success,
                  let focusedApp = focusedAppValue,
                  CFGetTypeID(focusedApp) == AXUIElementGetTypeID() else {
                return nil
            }
            focusedAppElement = focusedApp as! AXUIElement
        }

        AXUIElementSetMessagingTimeout(focusedAppElement, 0.25)

        var focusedElementValue: AnyObject?
        let elError = AXUIElementCopyAttributeValue(focusedAppElement, kAXFocusedUIElementAttribute as CFString, &focusedElementValue)
        guard elError == .success,
              let focusedElement = focusedElementValue,
              CFGetTypeID(focusedElement) == AXUIElementGetTypeID() else {
            return nil
        }

        let element = focusedElement as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.25)
        return element
    }

    nonisolated private static func replaceSelectionViaAccessibility(newText: String, pid: pid_t? = nil) -> Bool {
        guard let element = Self.focusedElement(pid: pid) else {
            return false
        }

        var isSettable: DarwinBoolean = false
        let settableStatus = AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &isSettable)
        guard settableStatus == .success, isSettable.boolValue else {
            return false
        }

        let before = axValueString(element)
        let setStatus = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, newText as CFTypeRef)
        guard let before else { return setStatus == .success }
        for _ in 0..<10 {
            if didAXValueChange(before: before, after: axValueString(element)) { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return false
    }

    /// Selected text exactly as the app reports it ("" when nothing is selected); nil only when the read itself failed.
    nonisolated private static func readRawSelectedText(pid: pid_t?) -> String? {
        guard let element = Self.focusedElement(pid: pid) else { return nil }
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    nonisolated private static func axValueString(_ element: AXUIElement) -> String? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    nonisolated static func didAXValueChange(before: String, after: String?) -> Bool {
        guard let after else { return false }
        return after != before
    }

    // MARK: - Accessibility Helpers

    private func getSelectionViaAccessibility(pid: pid_t? = nil) async -> (String, CGRect?)? {
        // AX IPC can block up to its messaging timeout per call; keep it off the main thread.
        guard let (text, axRect) = await Task.detached(priority: .userInitiated, operation: { Self.readSelectionViaAccessibility(pid: pid) }).value else {
            return nil
        }
        guard let axRect,
              let primaryScreen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first,
              primaryScreen.frame.height > 0 else {
            return (text, nil)
        }
        return (text, Self.convertCarbonAXRectToCocoa(axRect, primaryScreenHeight: primaryScreen.frame.height))
    }

    nonisolated private static func readSelectionViaAccessibility(pid: pid_t? = nil) -> (String, CGRect?)? {
        guard let element = Self.focusedElement(pid: pid) else {
            return nil
        }

        var selectedTextValue: AnyObject?
        let textError = AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &selectedTextValue)
        guard textError == .success, let text = selectedTextValue as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        var bounds: CGRect?
        var selectedRangeValue: AnyObject?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &selectedRangeValue) == .success,
           let rangeVal = selectedRangeValue {
            var boundsVal: AnyObject?
            if AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString, rangeVal, &boundsVal) == .success,
               let val = boundsVal,
               CFGetTypeID(val) == AXValueGetTypeID() {
                var rect = CGRect.zero
                if AXValueGetValue(val as! AXValue, .cgRect, &rect), rect.width > 1, rect.height > 1 {
                    bounds = rect
                }
            }
        }

        return (text, bounds)
    }

    nonisolated static func copiesLineWhenSelectionEmpty(bundleID: String?) -> Bool {
        guard let id = bundleID else { return false }
        let editors: Set<String> = [
            "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.visualstudio.code.oss",
            "com.todesktop.230313mzl4w4u92", "com.sublimetext.4", "com.sublimetext.3", "dev.zed.Zed"
        ]
        return editors.contains(id) || id.hasPrefix("com.jetbrains.")
    }

    /// Plain-text item marked so clipboard managers do not record it in their history.
    nonisolated static func makeTransientItem(text: String) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.transient"))
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"))
        return item
    }

    /// Editors such as VS Code and JetBrains copy the whole caret line plus a trailing newline when nothing is selected.
    nonisolated static func looksLikeEmptySelectionLineCopy(_ text: String) -> Bool {
        text.hasSuffix("\n") && text.filter { $0 == "\n" }.count == 1
    }

    nonisolated public static func convertCarbonAXRectToCocoa(_ rect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        let cocoaY = primaryScreenHeight - rect.origin.y - rect.height
        return CGRect(x: rect.origin.x, y: cocoaY, width: rect.width, height: rect.height)
    }

    // MARK: - Clipboard Simulation

    internal func getSelectionViaClipboard(timeout: TimeInterval = 0.15) async -> String? {
        let pasteboard = NSPasteboard.general
        settleLateCopy(pasteboard)
        if hasPendingRestore {
            // Put the user's clipboard back only while ours is still on the pasteboard; a newer copy by the user wins.
            if let original = savedOriginalItems, pasteboard.changeCount == restoreExpectedChangeCount {
                restorePasteboard(pasteboard, items: original)
            }
            savedOriginalItems = nil
            restoreExpectedChangeCount = nil
            currentRestoreTask?.cancel()
            currentRestoreTask = nil
        }
        let previousChangeCount = pasteboard.changeCount
        let previousItems = backupPasteboard(pasteboard)

        await simulateCopy()

        // Fast adaptive polling (6ms -> 10ms -> 14ms)
        let start = Date()
        var updated = false
        var pollInterval: UInt64 = 6_000_000 // 6ms
        while Date().timeIntervalSince(start) < timeout {
            if Task.isCancelled { break }
            if pasteboard.changeCount != previousChangeCount {
                updated = true
                break
            }
            try? await Task.sleep(nanoseconds: pollInterval)
            if Task.isCancelled { break }
            if pollInterval < 18_000_000 {
                pollInterval += 4_000_000
            }
        }

        guard updated else {
            // Nothing arrived yet, so the clipboard is untouched. A slow app may still answer the ⌘C after we
            // stopped waiting: watch for that and put the user's clipboard back.
            watchForLateCopy(pasteboard, baseline: previousChangeCount, items: previousItems)
            return nil
        }
        guard let copiedString = pasteboard.string(forType: .string), !copiedString.isEmpty else {
            // Restore previous items if copy didn't yield anything
            restorePasteboard(pasteboard, items: previousItems)
            return nil
        }

        // Restore user clipboard
        restorePasteboard(pasteboard, items: previousItems)
        return copiedString
    }

    private func watchForLateCopy(_ pasteboard: NSPasteboard, baseline: Int, items: [NSPasteboardItem]) {
        pendingLateCopy = (baseline, items)
        lateCopyTask?.cancel()
        lateCopyTask = Task { @MainActor in
            // Short on purpose: a change inside this window is taken for the late copy and undone,
            // so it must end before the user could plausibly copy something themselves.
            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 20_000_000)
                guard !Task.isCancelled else { return }
                if pasteboard.changeCount != baseline { break }
            }
            self.lateCopyTask = nil
            self.settleLateCopy(pasteboard)
        }
    }

    /// Restores the clipboard if a late answer to an earlier synthetic ⌘C replaced it, then stops watching.
    private func settleLateCopy(_ pasteboard: NSPasteboard) {
        lateCopyTask?.cancel()
        lateCopyTask = nil
        guard let pending = pendingLateCopy else { return }
        pendingLateCopy = nil
        if pasteboard.changeCount != pending.baseline {
            restorePasteboard(pasteboard, items: pending.items)
        }
    }

    private func simulateCopy() async {
        if let hook = Self.simulateCopyForTesting {
            await hook()
            return
        }
        let src = CGEventSource(stateID: .privateState)
        let cDown = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: true)
        cDown?.flags = .maskCommand
        cDown?.setIntegerValueField(.eventSourceUserData, value: 0x4C54_4C59)
        let cUp = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: false)
        cUp?.flags = .maskCommand
        cUp?.setIntegerValueField(.eventSourceUserData, value: 0x4C54_4C59)

        cDown?.post(tap: .cghidEventTap)
        try? await Task.sleep(nanoseconds: 12_000_000) // 12ms pause so frontmost app processes key down before key up
        cUp?.post(tap: .cghidEventTap)
    }

    private func simulatePaste() async {
        let src = CGEventSource(stateID: .privateState)
        let vDown = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true)
        vDown?.flags = .maskCommand
        let vUp = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        vUp?.flags = .maskCommand

        vDown?.post(tap: .cghidEventTap)
        try? await Task.sleep(nanoseconds: 12_000_000) // 12ms pause so frontmost app processes key down before key up
        vUp?.post(tap: .cghidEventTap)
    }

    // MARK: - Pasteboard Backup / Restore

    internal func backupPasteboard(_ pasteboard: NSPasteboard) -> [NSPasteboardItem] {
        Self.cloneItems(pasteboard.pasteboardItems ?? [])
    }

    internal func restorePasteboard(_ pasteboard: NSPasteboard, items: [NSPasteboardItem]) {
        pasteboard.clearContents()
        guard !items.isEmpty else { return }
        pasteboard.writeObjects(Self.cloneItems(items))
    }

    nonisolated private static func cloneItems(_ items: [NSPasteboardItem]) -> [NSPasteboardItem] {
        items.map { item in
            let newItem = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) {
                    newItem.setData(data, forType: type)
                }
            }
            return newItem
        }
    }
}
