import Foundation

public enum SayTypeState: Equatable, Sendable {
    case idle
    case hotkeyReceived
    case preparing
    /// Stays active for the whole live session, including while chunks are pasted.
    case recording(partialText: String, isLiveTypingPaused: Bool = false)
    case loadingModel
    case transcribing(partialText: String)
    case pasting(text: String)
    case finished(text: String)
    case failed(message: String)

    public var isBusy: Bool {
        switch self {
        case .idle, .finished, .failed:
            false
        case .hotkeyReceived, .preparing, .recording, .loadingModel, .transcribing, .pasting:
            true
        }
    }

    public var statusText: String {
        switch self {
        case .idle:
            "Ready"
        case .hotkeyReceived:
            "Hotkey pressed"
        case .preparing:
            "Preparing speech model"
        case let .recording(partialText, isLiveTypingPaused):
            switch (isLiveTypingPaused, partialText.isEmpty) {
            case (false, true): "Recording"
            case (false, false): "Recording: \(partialText)"
            case (true, true): "Recording (live typing paused)"
            case (true, false): "Recording (live typing paused): \(partialText)"
            }
        case .loadingModel:
            "Loading model…"
        case let .transcribing(partialText):
            partialText.isEmpty ? "Finishing transcript" : "Finishing: \(partialText)"
        case .pasting:
            "Pasting"
        case .finished:
            "Pasted"
        case let .failed(message):
            message
        }
    }
}

public enum SayTypeToggleAction: Equatable, Sendable {
    case showHotKeyThenStart
    case start
    case stop
    case ignore
}

public extension SayTypeState {
    func toggleAction(fromHotKey: Bool) -> SayTypeToggleAction {
        switch self {
        case .idle, .finished, .failed:
            fromHotKey ? .showHotKeyThenStart : .start
        case .recording:
            .stop
        case .hotkeyReceived, .preparing, .loadingModel, .transcribing, .pasting:
            .ignore
        }
    }
}

public extension SayTypeState {
    var isLiveTypingPaused: Bool {
        if case .recording(_, let isPaused) = self { return isPaused }
        return false
    }

    /// Returns self unchanged when not recording.
    func updatingPartialText(_ text: String) -> SayTypeState {
        guard case .recording(_, let isPaused) = self else { return self }
        return .recording(partialText: text, isLiveTypingPaused: isPaused)
    }

    /// Returns self unchanged when not recording.
    func updatingLiveTypingPaused(_ isPaused: Bool) -> SayTypeState {
        guard case .recording(let text, _) = self else { return self }
        return .recording(partialText: text, isLiveTypingPaused: isPaused)
    }
}
