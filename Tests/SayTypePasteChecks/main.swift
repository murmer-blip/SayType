import AppKit
import ApplicationServices
import Foundation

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
            let heartbeat = Task { @MainActor () -> Duration in
                var maxGap: Duration = .zero
                var lastTick = ContinuousClock.now
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(10))
                    let now = ContinuousClock.now
                    let gap = now - lastTick
                    if gap > maxGap { maxGap = gap }
                    lastTick = now
                }
                return maxGap
            }
            let svc12 = PasteService(
                pasteboard: board,
                isAccessibilityTrusted: { true },
                sendPaste: {
                    try await PasteService.postCommandV { _ in }
                },
                waitBeforePaste: {}
            )
            try await svc12.copyAndPaste("Heartbeat dictation")
            heartbeat.cancel()
            let maxHeartbeatGap = await heartbeat.value
            try expect(maxHeartbeatGap < .milliseconds(80), "Main actor must not stall for 80 ms during paste")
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

            print("SayTypePasteChecks: 18 checks passed")
        }
    }

    @MainActor
    static func main() async throws {
        try await Runner().run()
    }
}
