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
    private let worker: PasteboardWorker
    private let isAccessibilityTrusted: () -> Bool
    private let sendPaste: @Sendable () async throws -> Void
    private let waitBeforePaste: () async throws -> Void
    private let restoreDelay: Duration

    init(
        pasteboard: NSPasteboard = .general,
        isAccessibilityTrusted: @escaping () -> Bool = { AXIsProcessTrusted() },
        sendPaste: @escaping @Sendable () async throws -> Void = { try await PasteService.postCommandV() },
        waitBeforePaste: @escaping () async throws -> Void = {
            try await Task.sleep(for: .milliseconds(120))
        },
        restoreDelay: Duration = .milliseconds(500)
    ) {
        self.worker = PasteboardWorker(pasteboard: pasteboard)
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
        let prepared = try await worker.preparePaste(text)

        do {
            try await waitBeforePaste()
            try await worker.verifyUnchanged(expectedChangeCount: prepared.temporaryChangeCount)
            try await sendPaste()
        } catch {
            await worker.restoreImmediately(
                savedItems: prepared.savedItems,
                temporaryChangeCount: prepared.temporaryChangeCount
            )
            throw error
        }

        // Posting Cmd+V does not acknowledge when the target app reads the clipboard.
        // Keep the transcript available briefly in a detached background task, even if the caller cancels.
        await worker.scheduleRestore(
            savedItems: prepared.savedItems,
            temporaryChangeCount: prepared.temporaryChangeCount,
            delay: restoreDelay
        )
    }

    func awaitPendingRestore() async {
        await worker.awaitPendingRestore()
    }

    private nonisolated static func postCommandV() async throws {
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
            event.post(tap: .cghidEventTap)
            if index + 1 < cgEvents.count {
                // Use an uncancelled detached sleep so Command never sticks if the caller cancels mid-chord.
                await Task.detached {
                    try? await Task.sleep(for: .milliseconds(20))
                }.value
            }
        }
    }
}

private final class UncheckedPasteboardBox: @unchecked Sendable {
    let pasteboard: NSPasteboard

    init(_ pasteboard: NSPasteboard) {
        self.pasteboard = pasteboard
    }
}

private struct SavedPasteboardItem: Sendable {
    let representations: [(rawType: String, data: Data)]
}

private struct PreparedPaste: Sendable {
    let savedItems: [SavedPasteboardItem]
    let temporaryChangeCount: Int
}

private actor PasteboardWorker {
    private struct PendingRestore {
        let savedItems: [SavedPasteboardItem]
        let temporaryChangeCount: Int
    }

    private let pasteboardBox: UncheckedPasteboardBox
    private var pendingRestoreTask: Task<Void, Never>?
    private var pendingRestore: PendingRestore?

    init(pasteboard: NSPasteboard) {
        self.pasteboardBox = UncheckedPasteboardBox(pasteboard)
    }

    private var pasteboard: NSPasteboard {
        pasteboardBox.pasteboard
    }

    func preparePaste(_ text: String) throws -> PreparedPaste {
        let savedItems: [SavedPasteboardItem]
        if let pending = pendingRestore {
            pendingRestoreTask?.cancel()
            pendingRestoreTask = nil
            pendingRestore = nil
            if pasteboard.changeCount == pending.temporaryChangeCount {
                // Back-to-back paste before the 500 ms restore fired: carry forward the original clipboard.
                savedItems = pending.savedItems
            } else {
                savedItems = try snapshotClipboard()
            }
        } else {
            savedItems = try snapshotClipboard()
        }

        let temporaryChangeCount = pasteboard.clearContents()
        let didWrite = pasteboard.setString(text, forType: .string)
        guard didWrite else {
            restore(savedItems: savedItems, ifChangeCountEquals: temporaryChangeCount)
            throw PasteError.clipboardUnavailable
        }
        return PreparedPaste(savedItems: savedItems, temporaryChangeCount: temporaryChangeCount)
    }

    func verifyUnchanged(expectedChangeCount: Int) throws {
        guard pasteboard.changeCount == expectedChangeCount else {
            throw PasteError.clipboardChanged
        }
    }

    func restoreImmediately(savedItems: [SavedPasteboardItem], temporaryChangeCount: Int) {
        restore(savedItems: savedItems, ifChangeCountEquals: temporaryChangeCount)
    }

    func scheduleRestore(savedItems: [SavedPasteboardItem], temporaryChangeCount: Int, delay: Duration) {
        pendingRestoreTask?.cancel()
        pendingRestore = PendingRestore(
            savedItems: savedItems,
            temporaryChangeCount: temporaryChangeCount
        )
        pendingRestoreTask = Task.detached { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            await self?.completeScheduledRestore(expectedChangeCount: temporaryChangeCount)
        }
    }

    func awaitPendingRestore() async {
        while let task = pendingRestoreTask {
            await task.value
            if pendingRestoreTask == task {
                pendingRestoreTask = nil
            }
        }
    }

    private func completeScheduledRestore(expectedChangeCount: Int) {
        guard let pending = pendingRestore,
              pending.temporaryChangeCount == expectedChangeCount else {
            return
        }
        pendingRestore = nil
        pendingRestoreTask = nil
        restore(savedItems: pending.savedItems, ifChangeCountEquals: pending.temporaryChangeCount)
    }

    private func snapshotClipboard() throws -> [SavedPasteboardItem] {
        let originalChangeCount = pasteboard.changeCount
        // Materialize every representation before clearing the system clipboard.
        let savedItems: [SavedPasteboardItem] = try (pasteboard.pasteboardItems ?? []).map { item in
            var representations: [(rawType: String, data: Data)] = []
            representations.reserveCapacity(item.types.count)
            for type in item.types {
                guard let data = item.data(forType: type) else {
                    throw PasteError.clipboardUnavailable
                }
                representations.append((rawType: type.rawValue, data: data))
            }
            return SavedPasteboardItem(representations: representations)
        }
        guard pasteboard.changeCount == originalChangeCount else {
            throw PasteError.clipboardChanged
        }
        return savedItems
    }

    private func restore(savedItems: [SavedPasteboardItem], ifChangeCountEquals temporaryChangeCount: Int) {
        // A newer user copy takes precedence over our saved clipboard.
        guard pasteboard.changeCount == temporaryChangeCount else { return }
        pasteboard.clearContents()
        if !savedItems.isEmpty {
            let items: [NSPasteboardItem] = savedItems.map { saved in
                let item = NSPasteboardItem()
                for entry in saved.representations {
                    item.setData(entry.data, forType: NSPasteboard.PasteboardType(rawValue: entry.rawType))
                }
                return item
            }
            pasteboard.writeObjects(items)
        }
    }
}
