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

/// Every representation on a pasteboard, captured so it can be restored intact.
@MainActor
struct ClipboardSnapshot {
    private let restoreAction: @MainActor () -> Void

    // Capture every representation before changing the clipboard. Some Qt apps
    // advertise legacy formats with underscores that NSPasteboardItem lists
    // but refuses to read or write. Preserve those boards through Pasteboard
    // Services so even private, binary representations can be restored intact.
    static func capture(from pasteboard: NSPasteboard) throws -> ClipboardSnapshot {
        let items = pasteboard.pasteboardItems ?? []
        if items.contains(where: { $0.types.contains { $0.rawValue.contains("_") } }) {
            return ClipboardSnapshot(restoreAction: try captureLegacy(items, from: pasteboard))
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
        return ClipboardSnapshot(restoreAction: {
            pasteboard.clearContents()
            if !savedItems.isEmpty {
                pasteboard.writeObjects(savedItems)
            }
        })
    }

    func restore() { restoreAction() }

    private static func captureLegacy(
        _ items: [NSPasteboardItem],
        from pasteboard: NSPasteboard
    ) throws -> @MainActor () -> Void {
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
        let snapshot = try ClipboardSnapshot.capture(from: pasteboard)
        guard pasteboard.changeCount == originalChangeCount else {
            throw PasteError.clipboardChanged
        }

        let temporaryChangeCount = pasteboard.clearContents()
        let didWrite = pasteboard.setString(text, forType: .string)
        func restoreIfUnchanged() {
            guard pasteboard.changeCount == temporaryChangeCount else { return }
            snapshot.restore()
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
        interKeyDelay: Duration = .milliseconds(20),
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
                    try? await Task.sleep(for: interKeyDelay)
                }.value
            }
        }
    }
}

struct StreamingPasteTiming: Equatable, Sendable {
    var settleDelay: Duration = .milliseconds(40)
    var interKeyDelay: Duration = .milliseconds(8)
    var minimumChunkSpacing: Duration = .milliseconds(180)
    var restoreDelay: Duration = .milliseconds(500)
}

/// Only `.delivered` means the target app was sent the text.
enum StreamingEmissionResult: Equatable, Sendable {
    case delivered
    case skippedEmpty
    /// The user copied something. Permanent for this session.
    case clipboardOwnershipLost
    /// The target app was not frontmost at the moment of pasting.
    case targetInactive
    /// An earlier chunk failed while this one was queued, so order would break.
    case heldBehindFailure
    /// `finish()` or `cancel()` was called first.
    case sessionClosed
    case failed(PasteError)
}

enum StreamingCloseResult: Equatable, Sendable {
    case nothingToRestore
    case restored
    case clipboardOwnershipLost
}

/// Types one dictation session into the focused app, chunk by chunk.
/// Create one per session, and always call `finish()` or `cancel()`.
@MainActor
final class StreamingTextEmitter {
    static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    static let autoGeneratedType = NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")

    private enum Phase {
        case idle
        case open(snapshot: ClipboardSnapshot, expectedChangeCount: Int)
        case ownershipLost
        case closed
    }

    private let pasteboard: NSPasteboard
    private let timing: StreamingPasteTiming
    private let isAccessibilityTrusted: @MainActor () -> Bool
    private let isTargetActive: @MainActor () -> Bool
    private let sendPaste: @MainActor () async throws -> Void
    private let now: @MainActor () -> ContinuousClock.Instant
    private let sleep: @MainActor (Duration) async -> Void
    private var awaitPriorRestore: (@MainActor () async -> Void)?

    private var phase = Phase.idle
    private var lastEmission: Task<StreamingEmissionResult, Never>?
    private var closeTask: Task<StreamingCloseResult, Never>?
    private var lastChordAt: ContinuousClock.Instant?
    private var queuedCount = 0
    private var isHolding = false
    private var isCancelled = false
    private(set) var hasLostClipboardOwnership = false

    init(
        pasteboard: NSPasteboard = .general,
        timing: StreamingPasteTiming = StreamingPasteTiming(),
        isAccessibilityTrusted: @escaping @MainActor () -> Bool = { AXIsProcessTrusted() },
        isTargetActive: @escaping @MainActor () -> Bool = { true },
        awaitPriorRestore: (@MainActor () async -> Void)? = nil,
        sendPaste: (@MainActor () async throws -> Void)? = nil,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
        sleep: @escaping @MainActor (Duration) async -> Void = { duration in
            // Detached so a cancelled caller cannot shorten a clipboard read window.
            await Task.detached { try? await Task.sleep(for: duration) }.value
        }
    ) {
        self.pasteboard = pasteboard
        self.timing = timing
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.isTargetActive = isTargetActive
        self.awaitPriorRestore = awaitPriorRestore
        let interKeyDelay = timing.interKeyDelay
        self.sendPaste = sendPaste ?? {
            try await PasteService.postCommandV(interKeyDelay: interKeyDelay)
        }
        self.now = now
        self.sleep = sleep
    }

    /// Queues text synchronously, so call order is paste order.
    func enqueue(_ text: String) -> Task<StreamingEmissionResult, Never> {
        guard closeTask == nil else { return Task { .sessionClosed } }
        let previous = lastEmission
        queuedCount += 1
        let emission = Task { @MainActor in
            _ = await previous?.value
            let result = await self.deliver(text)
            self.recordOutcome(result)
            return result
        }
        lastEmission = emission
        return emission
    }

    func emit(_ text: String) async -> StreamingEmissionResult {
        await enqueue(text).value
    }

    /// Delivers everything queued, then restores the clipboard once.
    @discardableResult
    func finish() async -> StreamingCloseResult {
        await close(dropQueued: false).value
    }

    /// Drops chunks whose Cmd+V has not started, then restores the clipboard once.
    @discardableResult
    func cancel() async -> StreamingCloseResult {
        await close(dropQueued: true).value
    }

    /// Starts closing without waiting, so `isRestorePending` is true as soon as this returns.
    /// Safe to call again: the clipboard is restored once, and a later `dropQueued` still applies.
    @discardableResult
    func close(dropQueued: Bool) -> Task<StreamingCloseResult, Never> {
        if dropQueued { isCancelled = true }
        if let closeTask { return closeTask }
        let previous = lastEmission
        // Unstructured, and holds self: restoration outlives the caller.
        let task = Task { @MainActor in
            _ = await previous?.value
            await self.waitForPriorRestore()
            return await self.restoreClipboard()
        }
        closeTask = task
        return task
    }

    /// False once closing has started.
    var acceptsText: Bool { closeTask == nil }

    /// True from the start of closing until the clipboard is restored or given up.
    var isRestorePending: Bool {
        if case .closed = phase { return false }
        return closeTask != nil
    }

    /// Counterpart of `PasteService.isPasteActive`: the clipboard holds SayType's text, or is about
    /// to. False after the user copied something, because nothing is owed then.
    var isPasteActive: Bool {
        if isRestorePending || queuedCount > 0 { return true }
        if case .open = phase { return true }
        return false
    }

    /// Returns at once if closing has not started, so it never waits for a running dictation.
    func awaitPendingRestore() async {
        _ = await closeTask?.value
    }

    private func recordOutcome(_ result: StreamingEmissionResult) {
        queuedCount -= 1
        switch result {
        case .delivered, .skippedEmpty:
            break
        case .clipboardOwnershipLost, .targetInactive, .heldBehindFailure, .sessionClosed, .failed:
            isHolding = true
        }
        if queuedCount == 0 { isHolding = false }
    }

    private func deliver(_ text: String) async -> StreamingEmissionResult {
        guard !text.isEmpty else { return .skippedEmpty }
        if let refusal = currentRefusal() { return refusal }
        if isHolding { return .heldBehindFailure }
        guard isAccessibilityTrusted() else { return .failed(.accessibilityRequired) }

        await waitForPriorRestore()
        if let lastChordAt {
            // The target may still be reading the previous chunk.
            let remaining = timing.minimumChunkSpacing - lastChordAt.duration(to: now())
            if remaining > .zero { await sleep(remaining) }
        }

        // No suspension between these checks and publishing the chunk.
        if let refusal = currentRefusal() { return refusal }
        guard isTargetActive() else { return .targetInactive }
        do {
            try publish(text)
        } catch {
            return .failed(error as? PasteError ?? .clipboardUnavailable)
        }

        await sleep(timing.settleDelay)
        if let refusal = currentRefusal() { return refusal }
        guard isTargetActive() else { return .targetInactive }
        do {
            try await sendPaste()
        } catch {
            return .failed(error as? PasteError ?? .eventCreationFailed)
        }
        lastChordAt = now()
        return .delivered
    }

    /// Also detects a user copy and gives up the clipboard if there was one.
    private func currentRefusal() -> StreamingEmissionResult? {
        if isCancelled { return .sessionClosed }
        switch phase {
        case .idle:
            return nil
        case .ownershipLost:
            return .clipboardOwnershipLost
        case .closed:
            return .sessionClosed
        case .open(_, let expectedChangeCount):
            guard pasteboard.changeCount == expectedChangeCount else {
                loseOwnership()
                return .clipboardOwnershipLost
            }
            return nil
        }
    }

    private func loseOwnership() {
        hasLostClipboardOwnership = true
        phase = .ownershipLost
    }

    private func publish(_ text: String) throws {
        let snapshot: ClipboardSnapshot
        if case .open(let existing, _) = phase {
            snapshot = existing
        } else {
            let originalChangeCount = pasteboard.changeCount
            snapshot = try ClipboardSnapshot.capture(from: pasteboard)
            guard pasteboard.changeCount == originalChangeCount else {
                throw PasteError.clipboardChanged
            }
        }

        // Record ownership before writing, so a failed write is still restored on close.
        let changeCount = pasteboard.clearContents()
        phase = .open(snapshot: snapshot, expectedChangeCount: changeCount)

        let item = NSPasteboardItem()
        guard item.setString(text, forType: .string),
              item.setData(Data(), forType: Self.transientType),
              item.setData(Data(), forType: Self.autoGeneratedType),
              pasteboard.writeObjects([item]) else {
            throw PasteError.clipboardUnavailable
        }
    }

    private func waitForPriorRestore() async {
        guard let wait = awaitPriorRestore else { return }
        // Released after use so finished sessions do not keep each other alive.
        awaitPriorRestore = nil
        await wait()
    }

    private func restoreClipboard() async -> StreamingCloseResult {
        defer { phase = .closed }
        guard case .open(let snapshot, let expectedChangeCount) = phase else {
            return hasLostClipboardOwnership ? .clipboardOwnershipLost : .nothingToRestore
        }
        if pasteboard.changeCount == expectedChangeCount, let lastChordAt {
            let remaining = timing.restoreDelay - lastChordAt.duration(to: now())
            if remaining > .zero { await sleep(remaining) }
        }
        guard pasteboard.changeCount == expectedChangeCount else {
            hasLostClipboardOwnership = true
            return .clipboardOwnershipLost
        }
        snapshot.restore()
        return .restored
    }
}
