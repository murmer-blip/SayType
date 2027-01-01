import AppKit
import QuartzCore
import SayTypeCore

/// Shows dictation status near the bottom of the screen. Never takes focus or clicks.
@MainActor
final class RecordingPillController {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private static let fadeDuration: TimeInterval = 0.2

    private let panel: NSPanel
    private let pillView = RecordingPillView(frame: .zero)
    private var state = RecordingPillState.hidden
    /// Chosen when the pill appears, so it does not jump between screens while recording.
    private var visibleFrame = CGRect.zero
    private var dismissTask: Task<Void, Never>?

    /// Builds the panel up front, so the first dictation shows it without delay.
    init() {
        let size = CGSize(width: RecordingPillLayout.minimumWidth, height: RecordingPillLayout.height)
        panel = Panel(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.animationBehavior = .none
        panel.appearance = NSAppearance(named: .vibrantDark)
        panel.contentView = pillView
    }

    func render(_ newState: RecordingPillState) {
        let previous = state
        state = newState

        if case .listening(_, let level) = newState, previous.hasSameLayout(as: newState) {
            pillView.setLevel(level)
            return
        }

        // Any new state wins over a pending or running fade-out.
        dismissTask?.cancel()
        dismissTask = nil
        guard newState != .hidden else {
            hide()
            return
        }

        if previous == .hidden { visibleFrame = Self.currentVisibleFrame() }
        pillView.show(newState)
        let width = RecordingPillLayout.width(contentWidth: pillView.contentWidth, state: newState)
        panel.setFrame(RecordingPillLayout.frame(width: width, visibleFrame: visibleFrame), display: true)
        setAlpha(1, duration: 0)
        // Never makeKeyAndOrderFront or NSApp.activate: the target app must keep focus.
        panel.orderFrontRegardless()

        if let delay = newState.dismissDelay { dismiss(after: delay) }
    }

    private func dismiss(after delay: Duration) {
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.setAlpha(0, duration: Self.fadeDuration)
            try? await Task.sleep(for: .seconds(Self.fadeDuration))
            guard !Task.isCancelled, let self else { return }
            self.state = .hidden
            self.hide()
        }
    }

    private func hide() {
        pillView.show(.hidden)
        panel.orderOut(nil)
    }

    /// A zero duration also replaces an animation that is still running.
    private func setAlpha(_ alpha: CGFloat, duration: TimeInterval) {
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = duration
        panel.animator().alphaValue = alpha
        NSAnimationContext.endGrouping()
    }

    /// The pointer's screen, then the screen with keyboard focus, then any screen.
    private static func currentVisibleFrame() -> CGRect {
        let screens = NSScreen.screens
        let index = RecordingPillLayout.screenIndex(containing: NSEvent.mouseLocation, frames: screens.map(\.frame))
        let screen = index.map { screens[$0] } ?? NSScreen.main ?? screens.first
        return screen?.visibleFrame ?? .zero
    }
}

@MainActor
private final class RecordingPillView: NSVisualEffectView {
    private static let inset: CGFloat = 14
    private static let spacing: CGFloat = 8
    private static let barWidth: CGFloat = 3
    private static let barGap: CGFloat = 3
    private static let barMaximumHeight: CGFloat = 18
    private static let iconSize: CGFloat = 14

    private let label = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private let spinner = NSProgressIndicator()
    private let barsView = NSView()
    private let bars = (0..<RecordingPillLayout.barCount).map { _ in CALayer() }
    private var level: Float = 0
    private var displayLink: CADisplayLink?

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .hudWindow
        blendingMode = .behindWindow
        state = .active
        maskImage = Self.capsuleMask()

        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        barsView.wantsLayer = true
        for bar in bars {
            bar.backgroundColor = NSColor.systemOrange.cgColor
            bar.cornerRadius = Self.barWidth / 2
            barsView.layer?.addSublayer(bar)
        }
        for view in [barsView, icon, spinner, label] as [NSView] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private var leadingWidth: CGFloat {
        barsView.isHidden
            ? Self.iconSize
            : CGFloat(bars.count) * (Self.barWidth + Self.barGap) - Self.barGap
    }

    var contentWidth: CGFloat {
        let textWidth = label.stringValue.isEmpty ? 0 : label.intrinsicContentSize.width + Self.spacing
        return Self.inset * 2 + leadingWidth + textWidth
    }

    func show(_ pill: RecordingPillState) {
        label.stringValue = pill.text
        label.textColor = .white
        barsView.isHidden = true
        icon.isHidden = true
        icon.layer?.removeAllAnimations()
        spinner.stopAnimation(nil)
        level = 0

        switch pill {
        case .hidden:
            break
        case .preparing:
            showIcon("circle.fill", color: .systemOrange)
            startPulsing()
        case .listening(_, let level):
            barsView.isHidden = false
            self.level = level
        case .paused:
            showIcon("pause.fill", color: .systemYellow)
            label.textColor = .systemYellow
        case .loadingModel, .finishing:
            spinner.startAnimation(nil)
        case .finished:
            showIcon("checkmark", color: .systemGreen)
        case .failed:
            showIcon("exclamationmark.triangle.fill", color: .systemRed)
        }
        setBarsRunning(!barsView.isHidden)
        needsLayout = true
    }

    func setLevel(_ level: Float) { self.level = level }

    override func layout() {
        super.layout()
        let textWidth = label.stringValue.isEmpty ? 0 : label.intrinsicContentSize.width
        let gap = textWidth > 0 ? Self.spacing : 0
        let available = bounds.width - Self.inset * 2
        let fittedText = min(textWidth, max(0, available - leadingWidth - gap))
        let leading = Self.inset + max(0, (available - leadingWidth - gap - fittedText) / 2)

        barsView.frame = CGRect(
            x: leading, y: (bounds.height - Self.barMaximumHeight) / 2,
            width: leadingWidth, height: Self.barMaximumHeight
        )
        let iconFrame = CGRect(
            x: leading, y: (bounds.height - Self.iconSize) / 2, width: Self.iconSize, height: Self.iconSize
        )
        icon.frame = iconFrame
        spinner.frame = iconFrame
        let textHeight = label.intrinsicContentSize.height
        // The intrinsic size leaves out the label's side padding; without it every text is truncated.
        label.frame = label.frame(forAlignmentRect: CGRect(
            x: leading + leadingWidth + gap, y: (bounds.height - textHeight) / 2, width: fittedText, height: textHeight
        ))
        updateBars(phase: 0)
    }

    private func showIcon(_ symbol: String, color: NSColor) {
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.contentTintColor = color
        icon.isHidden = false
    }

    private func startPulsing() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        icon.wantsLayer = true
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1
        pulse.toValue = 0.35
        pulse.duration = 0.6
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        icon.layer?.add(pulse, forKey: "pulse")
    }

    /// Audio buffers can arrive only about ten times a second, so the bars run on their own clock.
    private func setBarsRunning(_ running: Bool) {
        if running, displayLink == nil {
            let link = displayLink(target: self, selector: #selector(tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 30, preferred: 30)
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else if !running {
            displayLink?.invalidate() // The link retains this view until then.
            displayLink = nil
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        updateBars(phase: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : link.timestamp)
    }

    private func updateBars(phase: Double) {
        let heights = RecordingPillLayout.barHeights(level: level, phase: phase)
        // The default 0.25 s implicit animation would blur speech; this only joins two updates.
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.08)
        for (index, bar) in bars.enumerated() {
            let height = max(Self.barWidth, CGFloat(heights[index]) * Self.barMaximumHeight)
            bar.frame = CGRect(
                x: CGFloat(index) * (Self.barWidth + Self.barGap),
                y: (Self.barMaximumHeight - height) / 2,
                width: Self.barWidth,
                height: height
            )
        }
        CATransaction.commit()
    }

    private static func capsuleMask() -> NSImage {
        let radius = RecordingPillLayout.height / 2
        let size = CGSize(width: radius * 2 + 1, height: radius * 2)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: 0, left: radius, bottom: 0, right: radius)
        image.resizingMode = .stretch
        return image
    }
}
