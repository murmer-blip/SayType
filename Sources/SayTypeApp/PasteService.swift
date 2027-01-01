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
            "Could not preserve the clipboard. Copy plain text and try again."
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
    private var terminationReply: (@MainActor () -> Void)?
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
        defer {
            preparingPaste = false
            finishTerminationIfNeeded()
        }

        let originalChangeCount = pasteboard.changeCount
        let restore = try captureClipboard()
        guard pasteboard.changeCount == originalChangeCount else {
            throw PasteError.clipboardChanged
        }

        let temporaryChangeCount = pasteboard.clearContents()
        let didWrite = pasteboard.setString(text, forType: .string)
        func restoreIfUnchanged() {
            guard pasteboard.changeCount == temporaryChangeCount else { return }
            restore()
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
            finishTerminationIfNeeded()
        }
    }

    // Capture every representation before changing the clipboard. Some Qt apps
    // advertise legacy formats with underscores that NSPasteboardItem lists
    // but refuses to read or write. Preserve those boards through Pasteboard
    // Services so even private, binary representations can be restored intact.
    private func captureClipboard() throws -> @MainActor () -> Void {
        let items = pasteboard.pasteboardItems ?? []
        if items.contains(where: { $0.types.contains { $0.rawValue.contains("_") } }) {
            return try captureLegacyClipboard(items)
        }
        let savedItems = try items.map { item in
            let saved = NSPasteboardItem()
            for type in item.types {
                guard let data = item.data(forType: type), saved.setData(data, forType: type) else {
                    throw PasteError.clipboardUnavailable
                }
            }
            return saved
        }
        return { [pasteboard] in
            pasteboard.clearContents()
            if !savedItems.isEmpty {
                pasteboard.writeObjects(savedItems)
            }
        }
    }

    private func captureLegacyClipboard(_ items: [NSPasteboardItem]) throws -> @MainActor () -> Void {
        let name = pasteboard.name == .general ? kPasteboardClipboard : pasteboard.name.rawValue
        var reference: Pasteboard?
        guard PasteboardCreate(name as CFString, &reference) == noErr, let reference else {
            throw PasteError.clipboardUnavailable
        }
        PasteboardSynchronize(reference)
        var count: Int = 0
        guard PasteboardGetItemCount(reference, &count) == noErr, count == items.count else {
            throw PasteError.clipboardChanged
        }

        struct Flavor {
            let type: CFString
            let data: CFData
            let flags: PasteboardFlavorFlags
        }
        var snapshot: [[Flavor]] = []
        for (index, item) in items.enumerated() {
            var id: PasteboardItemID?
            guard PasteboardGetItemIdentifier(reference, index + 1, &id) == noErr,
                  let id, !item.types.isEmpty else { throw PasteError.clipboardUnavailable }
            let flavors = try item.types.map { type in
                let key = type.rawValue as CFString
                var data: CFData?
                var flags: PasteboardFlavorFlags = []
                guard PasteboardCopyItemFlavorData(reference, id, key, &data) == noErr, let data,
                      PasteboardGetItemFlavorFlags(reference, id, key, &flags) == noErr else {
                    throw PasteError.clipboardUnavailable
                }
                // The system owns the translation and promise flags.
                let writable = flags.intersection([.senderOnly, .senderTranslated, .notSaved, .requestOnly])
                return Flavor(type: key, data: data, flags: writable)
            }
            snapshot.append(flavors)
        }
        return {
            PasteboardSynchronize(reference)
            guard PasteboardClear(reference) == noErr else { return }
            for (index, flavors) in snapshot.enumerated() {
                // Item IDs are opaque nonzero identifiers, never dereferenced.
                let id = PasteboardItemID(bitPattern: index + 1)!
                for flavor in flavors {
                    let result = PasteboardPutItemFlavor(reference, id, flavor.type, flavor.data, flavor.flags)
                    if result != noErr {
                        NSLog("SayType could not restore a clipboard format (status %d)", result)
                    }
                }
            }
        }
    }

    /// True from replacing the clipboard until it has been restored.
    var isPasteActive: Bool { preparingPaste || pendingRestore != nil }

    // A normal Quit can arrive between synthetic key events or while the
    // target still needs the clipboard. Reply once both steps are complete.
    func deferTerminationIfNeeded(_ reply: @escaping @MainActor () -> Void) -> Bool {
        guard isPasteActive else { return false }
        terminationReply = reply
        return true
    }

    private func finishTerminationIfNeeded() {
        guard !isPasteActive else { return }
        let reply = terminationReply
        terminationReply = nil
        reply?()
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
