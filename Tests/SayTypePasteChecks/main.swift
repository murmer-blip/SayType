import AppKit
import ApplicationServices
import Foundation

/// Time that moves only when the emitter sleeps or a check advances it.
@MainActor
final class ManualClock {
    private(set) var now = ContinuousClock.now
    private(set) var sleeps: [Duration] = []
    var onSleep: ((Duration) -> Void)?

    func sleep(_ duration: Duration) async {
        sleeps.append(duration)
        now = now.advanced(by: duration)
        onSleep?(duration)
        await Task.yield()
    }

    func advance(_ duration: Duration) { now = now.advanced(by: duration) }
}

/// Holds waiters until opened, so a check controls the exact order of events.
@MainActor
final class Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

@main
struct SayTypePasteChecks {
    enum CheckError: Error { case failed(String), simulatedPasteFailure }

    @MainActor
    final class Runner {
        let board = NSPasteboard.withUniqueName()
        var pastePostedAt: ContinuousClock.Instant = .now
        var fastReturnAt: ContinuousClock.Instant = .now

        func expect(_ condition: Bool, _ message: String) throws {
            if !condition { throw CheckError.failed(message) }
        }

        func seed(_ text: String) {
            board.clearContents()
            board.setString(text, forType: .string)
        }

        func service(
            waitBeforePaste: @escaping () async throws -> Void = {},
            _ paste: @escaping @MainActor @Sendable () async throws -> Void
        ) -> PasteService {
            PasteService(
                pasteboard: board,
                isAccessibilityTrusted: { true },
                sendPaste: { try await paste() },
                waitBeforePaste: waitBeforePaste
            )
        }

        // Qt can publish clipboard formats with underscores. AppKit lists these
        // formats but rejects them through NSPasteboardItem's typed getters.
        func checkLegacyFormats() async throws {
            var reference: Pasteboard?
            guard PasteboardCreate(board.name.rawValue as CFString, &reference) == noErr,
                  let reference else { throw CheckError.failed("Create private pasteboard") }
            let plain = NSPasteboard.PasteboardType.string.rawValue
            let rich = "com.trolltech.anymime.WeChat_RichEdit_Format"
            let payload = Data([0, 1, 255, 0, 42])
            let first = PasteboardItemID(bitPattern: 11)!
            let second = PasteboardItemID(bitPattern: 22)!
            func populate() throws {
                try expect(PasteboardClear(reference) == noErr, "Clear private pasteboard")
                for (id, name, data) in [(first, plain, Data("Original".utf8)), (first, rich, payload),
                                         (second, plain, Data("Second".utf8))] {
                    let status = PasteboardPutItemFlavor(reference, id, name as CFString, data as CFData, [])
                    try expect(status == noErr, "Publish original clipboard data")
                }
            }
            func verifyOriginal() throws {
                PasteboardSynchronize(reference)
                let items = board.pasteboardItems ?? []
                try expect(items.count == 2, "Preserve both clipboard items")
                try expect(items[0].string(forType: .string) == "Original", "Preserve plain text")
                try expect(items[1].string(forType: .string) == "Second", "Preserve item order")
                var id: PasteboardItemID?
                guard PasteboardGetItemIdentifier(reference, 1, &id) == noErr, let id else {
                    throw CheckError.failed("Read restored item")
                }
                var restored: CFData?
                let status = PasteboardCopyItemFlavorData(reference, id, rich as CFString, &restored)
                try expect(status == noErr && restored as Data? == payload, "Preserve opaque rich-text bytes")
            }

            try populate()
            let svc = service { [self] in
                try expect(board.string(forType: .string) == "你好", "Paste despite legacy format")
            }
            try await svc.copyAndPaste("你好")
            await svc.awaitPendingRestore()
            try verifyOriginal()

            do {
                try await service { throw CheckError.simulatedPasteFailure }.copyAndPaste("Failed")
                throw CheckError.failed("Expected failure with legacy format")
            } catch CheckError.simulatedPasteFailure {}
            try verifyOriginal()

            let replacement = service { [self] in seed("New copy") }
            try await replacement.copyAndPaste("Dictation")
            await replacement.awaitPendingRestore()
            try expect(board.string(forType: .string) == "New copy", "Never replace a newer copy")
        }

        func run() async throws {
            defer { board.releaseGlobally() }
            try await checkLegacyFormats()

            seed("Previously copied text")
            let svc1 = service { [self] in
                try expect(board.string(forType: .string) == "Dictation", "Target must receive the dictation")
            }
            try await svc1.copyAndPaste("Dictation")
            await svc1.awaitPendingRestore()
            try expect(board.string(forType: .string) == "Previously copied text", "Dictation overwrote the user's clipboard")

            let plainTranscript = "First.\n\nSecond.\n🇹🇼 😃 😂\t  End.\n"
            let svc2 = service { [self] in
                try expect(board.string(forType: .string) == plainTranscript, "Preserve whitespace and Unicode through paste")
                try expect(board.pasteboardItems?.first?.types == [.string], "Dictation must publish only plain text")
            }
            try await svc2.copyAndPaste(plainTranscript)
            await svc2.awaitPendingRestore()
            try expect(board.string(forType: .string) == "Previously copied text", "Restore clipboard after multiline paste")

            let richText = Data("{\\rtf1 Previously copied text}".utf8)
            let first = NSPasteboardItem()
            first.setString("Previously copied text", forType: .string)
            first.setData(richText, forType: .rtf)
            let second = NSPasteboardItem()
            second.setString("file:///tmp/example.txt", forType: .fileURL)
            board.clearContents()
            board.writeObjects([first, second])
            let svc3 = service {}
            try await svc3.copyAndPaste("Dictation")
            await svc3.awaitPendingRestore()
            try expect(board.pasteboardItems?.count == 2, "Preserve every clipboard item")
            try expect(board.pasteboardItems?[0].data(forType: .rtf) == richText, "Preserve rich text data")
            try expect(board.pasteboardItems?[1].string(forType: .fileURL) == "file:///tmp/example.txt", "Preserve file URLs")

            board.clearContents()
            let svc4 = service {}
            try await svc4.copyAndPaste("Dictation")
            await svc4.awaitPendingRestore()
            try expect(board.pasteboardItems?.isEmpty ?? true, "Restore an empty clipboard")

            seed("Original")
            let svc5 = service { [self] in seed("New copy") }
            try await svc5.copyAndPaste("Dictation")
            await svc5.awaitPendingRestore()
            try expect(board.string(forType: .string) == "New copy", "Never overwrite a newer copy")

            seed("Original")
            do {
                try await service { throw CheckError.simulatedPasteFailure }.copyAndPaste("Dictation")
                throw CheckError.failed("Expected simulated failure")
            } catch CheckError.simulatedPasteFailure {}
            try expect(board.string(forType: .string) == "Original", "Restore after a paste failure")

            seed("Original")
            let cancelled = Task { @MainActor [self] in
                withUnsafeCurrentTask { $0?.cancel() }
                try await service { throw CheckError.failed("Cancelled paste was sent") }.copyAndPaste("Dictation")
            }
            do {
                try await cancelled.value
                throw CheckError.failed("Expected cancellation")
            } catch is CancellationError {}
            try expect(board.string(forType: .string) == "Original", "Cancellation must preserve the clipboard")

            // Cancel at the real suspension boundary, after the clipboard was replaced.
            let duringPreparation = Task { @MainActor [self] in
                try await service(waitBeforePaste: { [self] in
                    try expect(board.string(forType: .string) == "Dictation", "Cancel only after replacing the clipboard")
                    withUnsafeCurrentTask { $0?.cancel() }
                    try await Task.sleep(for: .milliseconds(120))
                }) {
                    throw CheckError.failed("Cancelled paste was sent")
                }.copyAndPaste("Dictation")
            }
            do {
                try await duringPreparation.value
                throw CheckError.failed("Expected cancellation during preparation")
            } catch is CancellationError {}
            try expect(board.string(forType: .string) == "Original", "Restore when cancelled after replacing the clipboard")

            let svc9 = service { [self] in
                pastePostedAt = .now
                withUnsafeCurrentTask { $0?.cancel() }
            }
            try await Task { @MainActor in
                try await svc9.copyAndPaste("Dictation")
            }.value
            await svc9.awaitPendingRestore()
            try expect(ContinuousClock.now - pastePostedAt >= .milliseconds(500), "Cancellation after Cmd+V must not shorten the read window")
            try expect(board.string(forType: .string) == "Original", "Restore after cancellation during the read window")

            do {
                try await service(waitBeforePaste: { [self] in seed("Copied during preparation") }) {
                    throw CheckError.failed("Must not paste a newer user copy")
                }.copyAndPaste("Dictation")
                throw CheckError.failed("Expected clipboard change error")
            } catch PasteError.clipboardChanged {}
            try expect(board.string(forType: .string) == "Copied during preparation", "Preserve newer copies made before Cmd+V")

            // Check 11: copyAndPaste returns immediately after sendPaste (< 150 ms) while restore runs in background.
            seed("Original before fast return")
            let svc11 = service { [self] in
                fastReturnAt = .now
            }
            try await svc11.copyAndPaste("Fast dictation")
            let postPasteReturnDuration = ContinuousClock.now - fastReturnAt
            try expect(postPasteReturnDuration < .milliseconds(150), "copyAndPaste must return promptly after sendPaste without waiting 500 ms")
            try expect(board.string(forType: .string) == "Fast dictation", "Transcript must remain on clipboard during the read window")
            await svc11.awaitPendingRestore()
            try expect(board.string(forType: .string) == "Original before fast return", "Background restore must restore original clipboard")

            // Check 12: Main-actor heartbeat task runs smoothly without an 80 ms stall during async paste.
            seed("Original before heartbeat")
            var heartbeatRan = false
            var observedHeartbeat = false
            let svc12 = PasteService(
                pasteboard: board,
                isAccessibilityTrusted: { true },
                sendPaste: {
                    var first = true
                    try await PasteService.postCommandV { _ in
                        if first {
                            first = false
                            Task { @MainActor in heartbeatRan = true }
                        } else {
                            observedHeartbeat = heartbeatRan
                        }
                    }
                },
                waitBeforePaste: {}
            )
            try await svc12.copyAndPaste("Heartbeat dictation")
            try expect(observedHeartbeat, "Main actor must run other work between key events")
            await svc12.awaitPendingRestore()
            try expect(board.string(forType: .string) == "Original before heartbeat", "Restore clipboard after heartbeat check")

            // A second paste must preserve the first target’s entire read window.
            seed("Pre-dictation original")
            let sharedService = service {}
            try await sharedService.copyAndPaste("First dictation")
            try expect(board.string(forType: .string) == "First dictation", "First dictation must be on clipboard")
            let firstRead = Task { @MainActor [self] in
                try await Task.sleep(for: .milliseconds(250))
                try expect(board.string(forType: .string) == "First dictation", "Slow first target read the wrong transcript")
            }
            try await sharedService.copyAndPaste("Second dictation")
            try await firstRead.value
            try expect(board.string(forType: .string) == "Second dictation", "Second dictation must be on clipboard")
            await sharedService.awaitPendingRestore()
            try expect(board.string(forType: .string) == "Pre-dictation original", "Back-to-back paste must still restore original pre-dictation clipboard")

            // Releasing the service must not abandon clipboard restoration.
            seed("Original")
            try await service {}.copyAndPaste("Temporary")
            try await Task.sleep(for: .milliseconds(750))
            try expect(board.string(forType: .string) == "Original", "Restore after service release")

            // Cancel during the real chord, replacing only the event sink.
            let chord = Task { @MainActor in
                var events: [Int64] = []
                try await PasteService.postCommandV { event in
                    if events.isEmpty { withUnsafeCurrentTask { $0?.cancel() } }
                    let key = event.getIntegerValueField(.keyboardEventKeycode)
                    let down = key == 55 ? event.flags.contains(.maskCommand) : event.type == .keyDown
                    events.append(down ? key : -key)
                }
                return events
            }
            let events = try await chord.value
            try expect(events == [55, 9, -9, -55], "Cancellation must release V and Command")

            // Quit must wait for key-up and the entire read window, including
            // when the user copies something new or event delivery fails.
            for stage in ["prepare", "chord", "restore", "failure"] {
                seed("Original")
                var result: String?
                var deferred = false
                weak var current: PasteService?
                let quit = { @MainActor [self] in
                    deferred = current?.deferTerminationIfNeeded {
                        result = self.board.string(forType: .string)
                    } ?? false
                }
                let service = PasteService(
                    pasteboard: board, isAccessibilityTrusted: { true },
                    sendPaste: {
                        if stage == "failure" { throw CheckError.simulatedPasteFailure }
                        if stage == "chord" {
                            var first = true
                            try await PasteService.postCommandV { _ in
                                if first { first = false; quit() }
                            }
                        }
                    },
                    waitBeforePaste: { if stage == "prepare" || stage == "failure" { quit() } },
                    restoreDelay: .milliseconds(50)
                )
                current = service
                try expect(!service.deferTerminationIfNeeded({}), "Idle Quit should be immediate")
                do {
                    try await service.copyAndPaste("Transcript")
                    if stage == "restore" { quit(); seed("New copy") }
                    try expect(result == nil, "Quit must wait until the read window closes")
                } catch CheckError.simulatedPasteFailure where stage == "failure" {}
                await service.awaitPendingRestore()
                try expect(deferred, "Quit should be deferred during \(stage)")
                try expect(result == (stage == "restore" ? "New copy" : "Original"), "Wrong clipboard at Quit")
                try expect(!service.deferTerminationIfNeeded({}), "Quit must be allowed after cleanup")
            }

            // Repeated Quits while a second paste is queued get one reply, after the first
            // restore. Nothing is left over to fire during the second paste.
            seed("Original")
            var replies: [String?] = []
            var activeDuringSend = false
            weak var currentQueued: PasteService?
            let queued = service { activeDuringSend = currentQueued?.isPasteActive == true }
            currentQueued = queued
            try await queued.copyAndPaste("First")
            for _ in 0..<2 {
                let deferred = queued.deferTerminationIfNeeded { [self] in
                    replies.append(board.string(forType: .string))
                }
                try expect(deferred, "Quit should be deferred while the first target reads")
            }
            activeDuringSend = false
            try await queued.copyAndPaste("Second")
            try expect(activeDuringSend, "A paste must count as active while its keys are sent")
            await queued.awaitPendingRestore()
            try expect(replies == ["Original"], "Repeated Quits must get one reply, between the two pastes")
            try expect(!queued.isPasteActive, "No paste may remain active after cleanup")

            // A paste rejected because another is in progress must not release a deferred Quit.
            seed("Original")
            var rejected = false
            var repliedEarly = false
            var replied = false
            weak var currentBusy: PasteService?
            let busy = service(waitBeforePaste: {
                _ = currentBusy?.deferTerminationIfNeeded { replied = true }
                do { try await currentBusy?.copyAndPaste("Re-entrant") } catch PasteError.clipboardUnavailable {
                    rejected = true
                }
                repliedEarly = replied
            }) {}
            currentBusy = busy
            try await busy.copyAndPaste("Transcript")
            try expect(rejected && !repliedEarly && !replied, "A rejected paste must not release Quit")
            await busy.awaitPendingRestore()
            try expect(replied, "Quit must proceed after the original paste is cleaned up")
            try expect(board.string(forType: .string) == "Original", "Restore after a rejected paste")

            try await checkStreamingDelivery()
            try await checkStreamingOwnership()
            try await checkStreamingFailures()
            try await checkStreamingClose()
            try await checkStreamingLegacyFormats()
            try await checkStreamingChord()
            try await checkStreamingLifecycle()

            print("SayTypePasteChecks: 47 checks passed")
        }

        func emitter(
            clock: ManualClock,
            isTargetActive: @escaping @MainActor () -> Bool = { true },
            awaitPriorRestore: (@MainActor () async -> Void)? = nil,
            _ paste: @escaping @MainActor () async throws -> Void
        ) -> StreamingTextEmitter {
            StreamingTextEmitter(
                pasteboard: board,
                isAccessibilityTrusted: { true },
                isTargetActive: isTargetActive,
                awaitPriorRestore: awaitPriorRestore,
                sendPaste: paste,
                now: { clock.now },
                sleep: { await clock.sleep($0) }
            )
        }

        func expectSleeps(_ clock: ManualClock, _ milliseconds: [Int], _ message: String) throws {
            try expect(clock.sleeps == milliseconds.map { .milliseconds($0) }, "\(message): slept \(clock.sleeps)")
        }

        func expectBoard(_ text: String, _ message: String) throws {
            try expect(board.string(forType: .string) == text, message)
        }

        func checkStreamingDelivery() async throws {
            var received: [String?] = []
            let receive = { @MainActor [self] in received.append(board.string(forType: .string)) }

            // E1: Chunks arrive in order, and a rich clipboard is restored once at the end.
            let richText = Data("{\\rtf1 Original}".utf8)
            let first = NSPasteboardItem()
            first.setString("Original", forType: .string)
            first.setData(richText, forType: .rtf)
            let second = NSPasteboardItem()
            second.setString("file:///tmp/example.txt", forType: .fileURL)
            board.clearContents()
            board.writeObjects([first, second])
            let clock1 = ManualClock()
            let ordered = emitter(clock: clock1) { receive() }
            let emissions = ["One.", " Two.", " 三。"].map { ordered.enqueue($0) }
            let orderedClose = await ordered.finish()
            for emission in emissions {
                let result = await emission.value
                try expect(result == .delivered, "E1: Every chunk must be delivered")
            }
            try expect(received == ["One.", " Two.", " 三。"], "E1: Chunks must be pasted in call order")
            try expect(orderedClose == .restored, "E1: Closing must restore the clipboard")
            try expect(board.pasteboardItems?.count == 2, "E1: Restore every clipboard item")
            try expect(board.pasteboardItems?[0].types.contains(StreamingTextEmitter.transientType) == false, "E1: Markers must not outlive the session")
            try expect(board.pasteboardItems?[0].string(forType: .string) == "Original", "E1: Restore plain text")
            try expect(board.pasteboardItems?[0].data(forType: .rtf) == richText, "E1: Restore rich text bytes")
            try expect(board.pasteboardItems?[1].string(forType: .fileURL) == "file:///tmp/example.txt", "E1: Restore file URLs")
            try expectSleeps(clock1, [40, 180, 40, 180, 40, 500], "E1: Wrong schedule")

            // E2: Clipboard managers can recognise and skip a chunk.
            seed("Original")
            var types: [NSPasteboard.PasteboardType] = []
            let marked = emitter(clock: ManualClock()) { [self] in types = board.pasteboardItems?.first?.types ?? [] }
            let markedResult = await marked.emit("Marked")
            try expect(markedResult == .delivered, "E2: Deliver the marked chunk")
            try expect(
                Set(types).isSuperset(of: [
                    .string,
                    NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
                    NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"),
                ]),
                "E2: A chunk must carry text and both clipboard markers"
            )
            await marked.finish()

            // E3: Writing an item keeps the change count that clearContents() returned.
            let clearedCount = board.clearContents()
            let item = NSPasteboardItem()
            item.setString("Original", forType: .string)
            item.setData(Data(), forType: StreamingTextEmitter.transientType)
            item.setData(Data(), forType: StreamingTextEmitter.autoGeneratedType)
            try expect(board.writeObjects([item]), "E3: Write an item")
            try expect(board.changeCount == clearedCount, "E3: Writing must not change the count")
            var countAtPaste = 0
            let counted = emitter(clock: ManualClock()) { [self] in countAtPaste = board.changeCount }
            let countedResult = await counted.emit("Counted")
            try expect(countedResult == .delivered, "E3: Deliver the counted chunk")
            try expect(countAtPaste == clearedCount + 1, "E3: Publishing must change the count exactly once")
            try expect(board.changeCount == countAtPaste, "E3: Pasting must not change the count")
            await counted.finish()

            // E4: Time that already passed counts toward the spacing and the read window.
            seed("Original")
            received = []
            let clock4 = ManualClock()
            let spaced = emitter(clock: clock4) { receive() }
            _ = await spaced.emit("One.")
            clock4.advance(.seconds(1))
            _ = await spaced.emit(" Two.")
            clock4.advance(.seconds(1))
            let spacedClose = await spaced.finish()
            try expect(received == ["One.", " Two."], "E4: Deliver both chunks")
            try expect(spacedClose == .restored, "E4: Restore after a slow session")
            try expectBoard("Original", "E4: Restore the original clipboard")
            try expectSleeps(clock4, [40, 40], "E4: Never wait for time that already passed")

            // E5: Empty text never touches the clipboard.
            received = []
            let untouchedCount = board.changeCount
            let clock5 = ManualClock()
            let empty = emitter(clock: clock5) { receive() }
            let emptyResult = await empty.emit("")
            let emptyClose = await empty.finish()
            try expect(emptyResult == .skippedEmpty, "E5: Skip empty text")
            try expect(emptyClose == .nothingToRestore, "E5: Nothing to restore after empty text")
            try expect(board.changeCount == untouchedCount && received.isEmpty, "E5: Leave the clipboard alone")
            try expectSleeps(clock5, [], "E5: Empty text must not wait")

            // E6: Whitespace is real content.
            received = []
            let whitespace = emitter(clock: ManualClock()) { receive() }
            for text in ["\n\n", " "] {
                let result = await whitespace.emit(text)
                try expect(result == .delivered, "E6: Deliver whitespace")
            }
            try expect(received == ["\n\n", " "], "E6: Whitespace must arrive exactly")
            await whitespace.finish()
        }

        func checkStreamingOwnership() async throws {
            var received: [String?] = []
            let receive = { @MainActor [self] in received.append(board.string(forType: .string)) }

            // E7: A copy between chunks ends the session and is kept.
            seed("Original")
            let clock7 = ManualClock()
            let between = emitter(clock: clock7) { receive() }
            let beforeCopy = await between.emit("One.")
            seed("New copy")
            let copiedCount = board.changeCount
            let afterCopy = await between.emit(" Two.")
            let betweenClose = await between.finish()
            try expect(beforeCopy == .delivered && afterCopy == .clipboardOwnershipLost, "E7: Stop after a user copy")
            try expect(betweenClose == .clipboardOwnershipLost, "E7: Closing must report the lost clipboard")
            try expect(received == ["One."], "E7: Paste nothing after a user copy")
            try expectBoard("New copy", "E7: Keep the user's copy")
            try expect(board.changeCount == copiedCount, "E7: Never write after a user copy")
            try expectSleeps(clock7, [40], "E7: No read window is owed after a user copy")

            // E8: A copy during the settle delay must not be pasted.
            seed("Original")
            received = []
            let clock8 = ManualClock()
            clock8.onSleep = { [self] in if $0 == .milliseconds(40) { seed("New copy") } }
            let settling = emitter(clock: clock8) { receive() }
            let settlingResult = await settling.emit("One.")
            let settlingClose = await settling.finish()
            try expect(settlingResult == .clipboardOwnershipLost, "E8: Detect a copy during settle")
            try expect(settlingClose == .clipboardOwnershipLost, "E8: Closing must report the lost clipboard")
            try expect(received.isEmpty, "E8: Never paste the user's copy")
            try expectBoard("New copy", "E8: Keep the user's copy")
            try expectSleeps(clock8, [40], "E8: No read window is owed")

            // E9: A copy during the final read window is kept.
            seed("Original")
            let clock9 = ManualClock()
            clock9.onSleep = { [self] in if $0 == .milliseconds(500) { seed("New copy") } }
            let closing = emitter(clock: clock9) {}
            let closingResult = await closing.emit("One.")
            let closingClose = await closing.finish()
            try expect(closingResult == .delivered, "E9: Deliver before the copy")
            try expect(closingClose == .clipboardOwnershipLost, "E9: Detect a copy during the read window")
            try expect(closing.hasLostClipboardOwnership, "E9: Record the lost clipboard")
            try expectBoard("New copy", "E9: Keep the user's copy")
            try expectSleeps(clock9, [40, 500], "E9: Wrong schedule")

            // E10: Losing the clipboard also stops the chunks queued behind.
            seed("Original")
            received = []
            let clock10 = ManualClock()
            clock10.onSleep = { [self] _ in seed("New copy") }
            let queued = emitter(clock: clock10) { receive() }
            for emission in ["One.", " Two.", " Three."].map({ queued.enqueue($0) }) {
                let result = await emission.value
                try expect(result == .clipboardOwnershipLost, "E10: Every queued chunk must report the lost clipboard")
            }
            try expect(received.isEmpty, "E10: Paste nothing from the queue")
            await queued.finish()
            try expectBoard("New copy", "E10: Keep the user's copy")
            try expectSleeps(clock10, [40], "E10: Queued chunks must not wait")

            // E22: After a user copy nothing is owed, so Quit is free before closing.
            seed("Original")
            let released = emitter(clock: ManualClock()) {}
            let releasedFirst = await released.emit("One.")
            try expect(releasedFirst == .delivered && released.isPasteActive, "E22: Active while holding the clipboard")
            seed("New copy")
            let releasedSecond = await released.emit(" Two.")
            try expect(releasedSecond == .clipboardOwnershipLost, "E22: Detect the user copy")
            try expect(released.hasLostClipboardOwnership, "E22: Record the lost clipboard")
            try expect(!released.isPasteActive, "E22: Nothing is owed after a user copy")
            try expect(released.acceptsText && !released.isRestorePending, "E22: The session is not closing yet")
            await released.finish()
            try expectBoard("New copy", "E22: Keep the user's copy")
        }

        func checkStreamingFailures() async throws {
            var received: [String?] = []
            let receive = { @MainActor [self] in received.append(board.string(forType: .string)) }

            // E11: Switching apps during settle sends nothing, and the chunk can be retried.
            seed("Original")
            var isActive = true
            let clock11 = ManualClock()
            clock11.onSleep = { _ in isActive = false }
            let switched = emitter(clock: clock11, isTargetActive: { isActive }) { receive() }
            let inactive = await switched.emit("One.")
            try expect(inactive == .targetInactive && received.isEmpty, "E11: Never paste into another app")
            clock11.onSleep = nil
            isActive = true
            let retried = await switched.emit("One.")
            let switchedClose = await switched.finish()
            try expect(retried == .delivered && received == ["One."], "E11: A retry must deliver the chunk once")
            try expect(switchedClose == .restored, "E11: Restore after a retry")
            try expectBoard("Original", "E11: Restore the original clipboard")
            try expectSleeps(clock11, [40, 40, 500], "E11: Wrong schedule")

            // E12: Chunks queued behind a failure are held, then the queue works again.
            received = []
            isActive = false
            let untouchedCount = board.changeCount
            let clock12 = ManualClock()
            let held = emitter(clock: clock12, isTargetActive: { isActive }) {
                receive()
            }
            var results: [StreamingEmissionResult] = []
            let heldEmissions = ["One.", " Two.", " Three."].map { held.enqueue($0) }
            results.append(await heldEmissions[0].value)
            // The app is frontmost again, but pasting now would skip the first chunk.
            isActive = true
            for emission in heldEmissions.dropFirst() { results.append(await emission.value) }
            try expect(results == [.targetInactive, .heldBehindFailure, .heldBehindFailure], "E12: Hold chunks behind a failure")
            try expect(received.isEmpty && board.changeCount == untouchedCount, "E12: Held chunks must not touch the clipboard")
            let later = await held.emit("One.")
            try expect(later == .delivered && received == ["One."], "E12: Deliver once the queue has drained")
            await held.finish()
            try expectBoard("Original", "E12: Restore the original clipboard")

            // E13: A chord that could not be created sent nothing, so no read window is owed.
            let clock13 = ManualClock()
            let failing = emitter(clock: clock13) { throw PasteError.eventCreationFailed }
            let failed = await failing.emit("One.")
            try expect(failed == .failed(.eventCreationFailed), "E13: Report the event failure")
            try expectBoard("One.", "E13: The session still owns the clipboard")
            let failingClose = await failing.finish()
            try expect(failingClose == .restored, "E13: Restore after an event failure")
            try expectBoard("Original", "E13: Restore the original clipboard")
            try expectSleeps(clock13, [40], "E13: No read window without a paste")

            // E18: Without Accessibility the clipboard is never touched.
            received = []
            let untrustedCount = board.changeCount
            let clock18 = ManualClock()
            let untrusted = StreamingTextEmitter(
                pasteboard: board,
                isAccessibilityTrusted: { false },
                sendPaste: { receive() },
                now: { clock18.now },
                sleep: { await clock18.sleep($0) }
            )
            let untrustedResult = await untrusted.emit("One.")
            let untrustedClose = await untrusted.finish()
            try expect(untrustedResult == .failed(.accessibilityRequired), "E18: Report missing Accessibility")
            try expect(untrustedClose == .nothingToRestore, "E18: Nothing to restore")
            try expect(board.changeCount == untrustedCount && received.isEmpty, "E18: Leave the clipboard alone")
            try expectSleeps(clock18, [], "E18: Refuse without waiting")
        }

        func checkStreamingClose() async throws {
            var received: [String?] = []
            let receive = { @MainActor [self] in received.append(board.string(forType: .string)) }

            // E14: Cancelling during settle stops the chord. The gates guarantee that
            // closing starts after the chunk is published and before settle returns.
            seed("Original")
            let settleStarted = Gate()
            let settleEnds = Gate()
            var sleeps: [Duration] = []
            let cancelled = StreamingTextEmitter(
                pasteboard: board,
                isAccessibilityTrusted: { true },
                sendPaste: { receive() },
                sleep: {
                    sleeps.append($0)
                    settleStarted.open()
                    await settleEnds.wait()
                }
            )
            let dropped = cancelled.enqueue("Dropped")
            await settleStarted.wait()
            try expectBoard("Dropped", "E14: Cancel only after publishing the chunk")
            let cancelling = cancelled.close(dropQueued: true)
            try expect(cancelled.isRestorePending, "E14: Closing starts at once")
            settleEnds.open()
            let droppedResult = await dropped.value
            let cancelledClose = await cancelling.value
            let repeatedCancel = await cancelled.cancel()
            try expect(droppedResult == .sessionClosed && received.isEmpty, "E14: Cancelled text must not be pasted")
            try expect(cancelledClose == .restored && repeatedCancel == .restored, "E14: Cancelling must restore")
            try expectBoard("Original", "E14: Restore the original clipboard")
            try expect(sleeps == [.milliseconds(40)], "E14: No read window without a paste")

            // E15: Closing twice restores once, and a closed session takes no text.
            let clock15 = ManualClock()
            let twice = emitter(clock: clock15) { receive() }
            _ = await twice.emit("One.")
            let publishedCount = board.changeCount
            let firstClose = await twice.finish()
            try expect(board.changeCount == publishedCount + 1, "E15: Restore the clipboard once")
            let secondClose = await twice.finish()
            try expect(firstClose == .restored && secondClose == firstClose, "E15: Closing again returns the same result")
            let late = await twice.emit(" Late.")
            try expect(late == .sessionClosed && !twice.acceptsText, "E15: A closed session takes no text")
            try expect(received == ["One."], "E15: Paste nothing after closing")
            try expect(board.changeCount == publishedCount + 1, "E15: Never write after closing")
            try expectBoard("Original", "E15: Restore the original clipboard")
            try expectSleeps(clock15, [40, 500], "E15: Wait for one read window")

            // E16: The snapshot is taken after the previous session gave the clipboard back.
            seed("Earlier chunk")
            received = []
            var priorWaits = 0
            let following = emitter(clock: ManualClock(), awaitPriorRestore: { [self] in
                priorWaits += 1
                seed("Original")
            }) { receive() }
            _ = await following.emit("One.")
            _ = await following.emit(" Two.")
            let followingClose = await following.finish()
            try expect(received == ["One.", " Two."] && priorWaits == 1, "E16: Wait once for the previous session")
            try expect(followingClose == .restored, "E16: Restore after the previous session")
            try expectBoard("Original", "E16: Never restore an earlier chunk")
        }

        // E17: Opaque Qt formats survive a session with several chunks.
        func checkStreamingLegacyFormats() async throws {
            var reference: Pasteboard?
            guard PasteboardCreate(board.name.rawValue as CFString, &reference) == noErr,
                  let reference else { throw CheckError.failed("E17: Create private pasteboard") }
            let plain = NSPasteboard.PasteboardType.string.rawValue
            let rich = "com.trolltech.anymime.WeChat_RichEdit_Format"
            let payload = Data([0, 1, 255, 0, 42])
            let first = PasteboardItemID(bitPattern: 11)!
            let second = PasteboardItemID(bitPattern: 22)!
            try expect(PasteboardClear(reference) == noErr, "E17: Clear private pasteboard")
            for (id, name, data) in [(first, plain, Data("Original".utf8)), (first, rich, payload),
                                     (second, plain, Data("Second".utf8))] {
                let status = PasteboardPutItemFlavor(reference, id, name as CFString, data as CFData, [])
                try expect(status == noErr, "E17: Publish original clipboard data")
            }

            var received: [String?] = []
            let session = emitter(clock: ManualClock()) { [self] in
                received.append(board.string(forType: .string))
            }
            for text in ["One.", " 二。"] {
                let result = await session.emit(text)
                try expect(result == .delivered, "E17: Deliver despite a legacy format")
            }
            let close = await session.finish()
            try expect(received == ["One.", " 二。"] && close == .restored, "E17: Restore after both chunks")

            PasteboardSynchronize(reference)
            let items = board.pasteboardItems ?? []
            try expect(items.count == 2, "E17: Restore both clipboard items")
            try expect(items[0].string(forType: .string) == "Original", "E17: Restore plain text")
            try expect(items[1].string(forType: .string) == "Second", "E17: Restore item order")
            var id: PasteboardItemID?
            guard PasteboardGetItemIdentifier(reference, 1, &id) == noErr, let id else {
                throw CheckError.failed("E17: Read restored item")
            }
            var restored: CFData?
            let status = PasteboardCopyItemFlavorData(reference, id, rich as CFString, &restored)
            try expect(status == noErr && restored as Data? == payload, "E17: Restore opaque bytes")
        }

        // E19: The faster chord sends the same four events, with the requested gaps.
        func checkStreamingChord() async throws {
            for (gap, total) in [(8, 24), (30, 90)] {
                var events: [Int64] = []
                let startedAt = ContinuousClock.now
                try await PasteService.postCommandV(interKeyDelay: .milliseconds(gap)) { event in
                    let key = event.getIntegerValueField(.keyboardEventKeycode)
                    let down = key == 55 ? event.flags.contains(.maskCommand) : event.type == .keyDown
                    events.append(down ? key : -key)
                }
                try expect(ContinuousClock.now - startedAt >= .milliseconds(total), "E19: Keep \(gap) ms between key events")
                try expect(events == [55, 9, -9, -55], "E19: Send the same four key events")
            }
        }

        func checkStreamingLifecycle() async throws {
            // E20: The flags that Quit and alerts depend on, with a real read window.
            seed("Original")
            var postedAt = ContinuousClock.now
            let live = StreamingTextEmitter(
                pasteboard: board,
                // No spacing, so text sent while closing is refused only because of closing.
                timing: StreamingPasteTiming(minimumChunkSpacing: .zero, restoreDelay: .milliseconds(50)),
                isAccessibilityTrusted: { true },
                sendPaste: { postedAt = .now }
            )
            try expect(!live.isPasteActive && !live.isRestorePending, "E20: A new session owes nothing")
            try expect(live.acceptsText, "E20: A new session takes text")
            let emission = live.enqueue("Live")
            try expect(live.isPasteActive && !live.isRestorePending, "E20: Queued text counts as active at once")
            let result = await emission.value
            try expect(result == .delivered, "E20: Deliver the chunk")
            try expect(live.isPasteActive && !live.isRestorePending, "E20: Active while the chunk is on the clipboard")
            live.close(dropQueued: false)
            try expect(live.isPasteActive && live.isRestorePending, "E20: Closing is visible at once")
            try expect(!live.acceptsText, "E20: A closing session takes no text")
            let late = await live.emit(" Late.")
            try expect(late == .sessionClosed, "E20: Refuse text while the restore is still pending")
            await live.awaitPendingRestore()
            try expect(ContinuousClock.now - postedAt >= .milliseconds(50), "E20: Keep the whole read window")
            try expect(!live.isPasteActive && !live.isRestorePending, "E20: Nothing is owed after closing")
            try expectBoard("Original", "E20: Restore the original clipboard")

            // E21: Waiting on a running session returns at once.
            let clock21 = ManualClock()
            let running = emitter(clock: clock21) {}
            _ = await running.emit("Phrase")
            await running.awaitPendingRestore()
            try expectBoard("Phrase", "E21: Waiting must not close the session")
            try expect(running.isPasteActive && running.acceptsText, "E21: The session must stay open")
            try expectSleeps(clock21, [40], "E21: Waiting must not sleep")
            await running.finish()
            try expectBoard("Original", "E21: Restore the original clipboard")

            // E23: Live typing that is cancelled behind a classic paste cannot deadlock Quit.
            let classic = PasteService(
                pasteboard: board,
                isAccessibilityTrusted: { true },
                sendPaste: {},
                waitBeforePaste: {},
                restoreDelay: .milliseconds(50)
            )
            try await classic.copyAndPaste("Classic")
            var replies: [String?] = []
            let deferred = classic.deferTerminationIfNeeded { [self] in
                replies.append(board.string(forType: .string))
            }
            try expect(deferred, "E23: Quit should be deferred while the classic target reads")
            var received: [String?] = []
            let behind = emitter(clock: ManualClock(), awaitPriorRestore: { await classic.awaitPendingRestore() }) { [self] in
                received.append(board.string(forType: .string))
            }
            let waiting = behind.enqueue("Live")
            let behindClose = await behind.close(dropQueued: true).value
            try expectBoard("Original", "E23: Restore the original clipboard before closing ends")
            let waitingResult = await waiting.value
            try expect(waitingResult == .sessionClosed && received.isEmpty, "E23: Type nothing after cancelling")
            try expect(behindClose == .nothingToRestore, "E23: Live typing never owned the clipboard")
            try expect(!behind.isPasteActive && !behind.isRestorePending, "E23: Live typing owes nothing")
            try expect(replies == ["Original"], "E23: The deferred Quit gets one reply after the restore")
            try expect(!classic.deferTerminationIfNeeded({}), "E23: Quit must be allowed after cleanup")
        }
    }

    @MainActor
    static func main() async throws {
        try await Runner().run()
    }
}
