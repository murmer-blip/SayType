import CoreGraphics
import Foundation

/// Why live typing is holding text back. The session keeps recording in every case.
public enum LiveTypingPauseReason: Equatable, Sendable {
    /// Another app is frontmost. Clears when the target app returns.
    case windowSwitched
    /// The user copied something. Permanent for this session.
    case clipboardChanged
    /// The paste itself failed, for example without Accessibility. Retried with the next phrase.
    case pasteFailed

    public var pillText: String {
        switch self {
        case .windowSwitched: "Paused (window switched)"
        case .clipboardChanged: "Clipboard changed — live typing paused"
        case .pasteFailed: "Couldn’t type — live typing paused"
        }
    }

    /// Shown in the menu and tooltip while recording continues.
    public var statusNotice: String {
        switch self {
        case .windowSwitched: "Window switched — live typing paused"
        case .clipboardChanged, .pasteFailed: pillText
        }
    }

    /// Shown when the session ends with text that was never typed.
    public var stoppedMessage: String {
        switch self {
        case .windowSwitched: "Stopped — focus changed, remaining text not pasted"
        case .clipboardChanged: "Stopped — clipboard changed, remaining text not pasted"
        case .pasteFailed: "Stopped — remaining text could not be pasted"
        }
    }
}

public enum RecordingPillState: Equatable, Sendable {
    case hidden
    case preparing
    case listening(badge: String, level: Float)
    case paused(reason: LiveTypingPauseReason)
    case loadingModel
    case finishing
    case finished
    case failed(message: String)

    /// nil means the state stays until it is replaced.
    public var dismissDelay: Duration? {
        switch self {
        case .finished: .milliseconds(600)
        case .failed: .seconds(2)
        case .hidden, .preparing, .listening, .paused, .loadingModel, .finishing: nil
        }
    }

    public var text: String {
        switch self {
        case .hidden: ""
        case .preparing: "Preparing…"
        case .listening(let badge, _): badge
        case .paused(let reason): reason.pillText
        case .loadingModel: "Loading model…"
        case .finishing: "Finishing…"
        case .finished: "Done"
        case .failed(let message): message
        }
    }

    /// Returns self unchanged unless listening.
    public func updatingLevel(_ level: Float) -> RecordingPillState {
        guard case .listening(let badge, _) = self else { return self }
        return .listening(badge: badge, level: level)
    }

    /// True when only the microphone level differs, so the layout can be kept.
    public func hasSameLayout(as other: RecordingPillState) -> Bool {
        updatingLevel(0) == other.updatingLevel(0)
    }
}

/// Pure geometry for the pill, kept apart from AppKit so it can be tested.
public enum RecordingPillLayout {
    public static let height: CGFloat = 34
    public static let bottomMargin: CGFloat = 64
    public static let minimumWidth: CGFloat = 140
    public static let maximumWidth: CGFloat = 220
    /// Pause reasons and errors need more room than the ordinary states.
    public static let maximumMessageWidth: CGFloat = 380
    public static let barCount = 7

    public static func width(contentWidth: CGFloat, state: RecordingPillState) -> CGFloat {
        let limit: CGFloat = switch state {
        case .paused, .failed: maximumMessageWidth
        case .hidden, .preparing, .listening, .loadingModel, .finishing, .finished: maximumWidth
        }
        return min(max(contentWidth.rounded(.up), minimumWidth), limit)
    }

    /// Bottom centre of `visibleFrame`, kept inside it on very small screens.
    public static func frame(width: CGFloat, visibleFrame: CGRect) -> CGRect {
        let x = (visibleFrame.midX - width / 2).rounded()
        let y = min(visibleFrame.minY + bottomMargin, max(visibleFrame.minY, visibleFrame.maxY - height))
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// Index of the screen whose full frame contains `point`, if any.
    public static func screenIndex(containing point: CGPoint, frames: [CGRect]) -> Int? {
        // CGRect.contains excludes the top edge, where the pointer rests at the menu bar.
        frames.firstIndex { point.x >= $0.minX && point.x < $0.maxX && point.y >= $0.minY && point.y <= $0.maxY }
    }

    /// Bar heights in 0...1. `phase` is in seconds and only adds movement while there is sound.
    public static func barHeights(level: Float, phase: Double) -> [Float] {
        let weights: [Float] = [0.45, 0.7, 0.9, 1, 0.9, 0.7, 0.45]
        let clamped = min(max(level.isFinite ? level : 0, 0), 1)
        return weights.enumerated().map { index, weight in
            let wobble = 0.8 + 0.2 * Float(sin(phase * 9 + Double(index) * 1.3))
            return min(max(clamped * weight * wobble, 0.12), 1)
        }
    }
}
