import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

enum PasteError: LocalizedError {
    case accessibilityRequired
    case eventCreationFailed
    case clipboardUnavailable
    case clipboardChanged

    var errorDescription: String? {
        switch self {
        case .accessibilityRequired:
            "Grant Accessibility to SayType so it can paste."
        case .eventCreationFailed:
            "Could not create the paste keyboard event."
        case .clipboardUnavailable:
            "Could not preserve the clipboard. Try dictating again."
        case .clipboardChanged:
            "The clipboard changed before SayType could paste. Try dictating again."
        }
    }
}

@MainActor
final class PasteService {
    private let pasteboard: NSPasteboard
    private var pendingRestore: Task<Void, Never>?
    private var preparingPaste = false
    private let isAccessibilityTrusted: () -> Bool
    private let sendPaste: @MainActor () async throws -> Void
    private let waitBeforePaste: () async throws -> Void
    private let restoreDelay: Duration

    init(
        pasteboard: NSPasteboard = .general,
        isAccessibilityTrusted: @escaping () -> Bool = { AXIsProcessTrusted() },
        sendPaste: @escaping @MainActor () async throws -> Void = { try await PasteService.postCommandV() },
        waitBeforePaste: @escaping () async throws -> Void = {
            try await Task.sleep(for: .milliseconds(120))
        },
        restoreDelay: Duration = .milliseconds(500)
    ) {
        self.pasteboard = pasteboard
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.sendPaste = sendPaste
        self.waitBeforePaste = waitBeforePaste
        self.restoreDelay = restoreDelay
    }

    func copyAndPaste(_ text: String) async throws {
        guard isAccessibilityTrusted() else {
            PermissionPrompter.promptForAccessibility()
            throw PasteError.accessibilityRequired
        }

        try Task.checkCancellation()
        // Keep AppKit promise fulfillment on the main thread. Let recording resume
        // immediately, but never replace a transcript while a target may still read it.
        await awaitPendingRestore()
        try Task.checkCancellation()
        guard !preparingPaste else { throw PasteError.clipboardUnavailable }
        preparingPaste = true
        defer { preparingPaste = false }

        let originalChangeCount = pasteboard.changeCount
        // Materialize every representation before clearing the system clipboard.
        let savedItems = try (pasteboard.pasteboardItems ?? []).map { item in
            let saved = NSPasteboardItem()
            for type in item.types {
                guard let data = item.data(forType: type), saved.setData(data, forType: type) else {
                    throw PasteError.clipboardUnavailable
                }
            }
            return saved
        }
        guard pasteboard.changeCount == originalChangeCount else {
            throw PasteError.clipboardChanged
        }

        let temporaryChangeCount = pasteboard.clearContents()
        let didWrite = pasteboard.setString(text, forType: .string)
        func restoreIfUnchanged() {
            guard pasteboard.changeCount == temporaryChangeCount else { return }
            pasteboard.clearContents()
            if !savedItems.isEmpty {
                pasteboard.writeObjects(savedItems)
            }
        }

        do {
            guard didWrite else { throw PasteError.clipboardUnavailable }
            try await waitBeforePaste()
            try Task.checkCancellation()
            guard pasteboard.changeCount == temporaryChangeCount else {
                throw PasteError.clipboardChanged
            }
            try await sendPaste()
        } catch {
            restoreIfUnchanged()
            throw error
        }

        // An unstructured task outlives cancellation or release of the caller.
        pendingRestore = Task { @MainActor in
            try? await Task.sleep(for: restoreDelay)
            restoreIfUnchanged()
            pendingRestore = nil
        }
    }

    func awaitPendingRestore() async {
        while let task = pendingRestore { await task.value }
    }

    static func postCommandV(
        post: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }
    ) async throws {
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            throw PasteError.eventCreationFailed
        }

        let commandKey = CGKeyCode(55)
        let vKey = CGKeyCode(9)
        let events: [(CGKeyCode, Bool, CGEventFlags)] = [
            (commandKey, true, .maskCommand),
            (vKey, true, .maskCommand),
            (vKey, false, .maskCommand),
            (commandKey, false, []),
        ]

        // Pre-construct all 4 events so once Command key-down is posted, key-up events always complete.
        let cgEvents: [CGEvent] = try events.map { key, down, flags in
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down) else {
                throw PasteError.eventCreationFailed
            }
            event.flags = flags
            return event
        }

        for (index, event) in cgEvents.enumerated() {
            post(event)
            if index + 1 < cgEvents.count {
                // Use an uncancelled detached sleep so Command never sticks if the caller cancels mid-chord.
                await Task.detached {
                    try? await Task.sleep(for: .milliseconds(20))
                }.value
            }
        }
    }
}
