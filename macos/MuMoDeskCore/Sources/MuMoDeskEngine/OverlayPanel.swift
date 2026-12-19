import AppKit
import QuartzCore

/// Actions offered on an overlay, from its hover HUD or its context menu.
public enum OverlayAction: Sendable, CaseIterable {
    case togglePlayback, flip, toggleQuickEdgeRemoval, toggleClickThrough, duplicate, close
}

/// What an overlay panel shows. Changing anything except `frames` keeps the decoded frames.
struct OverlayAppearance {
    var isPlaying: Bool
    var flipHorizontal: Bool
    var removeBackground: Bool
    var clickThrough: Bool
    var opacity: Double
}

/// A borderless, non-activating, transparent panel that shows one animated overlay on every Space.
/// Animation runs as a `CAKeyframeAnimation` on the layer's `contents`, so WindowServer composites
/// each frame on the GPU and the app does no per-frame work.
@MainActor
final class OverlayPanel: NSPanel {
    var onAction: ((OverlayAction) -> Void)?
    /// Called once a drag ends, with the new AppKit frame.
    var onMoved: ((CGRect) -> Void)?

    let contentLayer = CALayer()
    private let hud = OverlayHUD()
    private var overlayState = OverlayAppearance(
        isPlaying: true, flipHorizontal: false, removeBackground: false, clickThrough: false,
        opacity: 1)
    private var isApplyingFrame = false
    private var moveSave: DispatchWorkItem?
    private var hideHUD: DispatchWorkItem?

    init() {
        super.init(
            contentRect: CGRect(x: 0, y: 0, width: 1, height: 1),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none

        let view = OverlayContentView()
        view.panel = self
        view.wantsLayer = true
        contentLayer.contentsGravity = .resizeAspect
        contentLayer.frame = view.bounds
        contentLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        view.layer?.addSublayer(contentLayer)
        contentView = view

        hud.onAction = { [weak self] action in self?.onAction?(action) }
        hud.onHover = { [weak self] inside in self?.hover(inside) }
        hud.dragTarget = self
        NotificationCenter.default.addObserver(
            self, selector: #selector(didMove), name: NSWindow.didMoveNotification, object: self)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func setFrameWithoutSaving(_ frame: CGRect) {
        guard frame != self.frame else { return }
        isApplyingFrame = true
        setFrame(frame, display: true)
        isApplyingFrame = false
    }

    /// Set while the system wants every overlay still; the saved play state is left alone.
    var systemPaused = false {
        didSet { setPlaying(isAnimating) }
    }

    private var isAnimating: Bool { overlayState.isPlaying && !systemPaused }

    func apply(_ appearance: OverlayAppearance) {
        overlayState = appearance
        alphaValue = appearance.opacity
        ignoresMouseEvents = appearance.clickThrough
        if appearance.clickThrough { hud.hide(reduceMotion: true) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.transform = appearance.flipHorizontal
            ? CATransform3DMakeScale(-1, 1, 1) : CATransform3DIdentity
        CATransaction.commit()
        setPlaying(isAnimating)
        hud.update(appearance)
    }

    /// Shows `frames` in `schedule` order; a single frame is shown as a still image.
    func show(frames: [CGImage], schedule: PlaybackSchedule) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.removeAnimation(forKey: "frames")
        contentLayer.speed = 1
        contentLayer.timeOffset = 0
        contentLayer.beginTime = 0
        contentLayer.contents = frames.first
        if frames.count > 1 {
            let animation = CAKeyframeAnimation(keyPath: "contents")
            animation.values = schedule.frames.map { frames[$0] }
            animation.keyTimes = schedule.keyTimes.map { NSNumber(value: $0) }
            animation.calculationMode = .discrete
            animation.duration = schedule.duration
            animation.repeatCount = schedule.repeats ? .infinity : 1
            animation.fillMode = .forwards
            animation.isRemovedOnCompletion = false
            contentLayer.add(animation, forKey: "frames")
            if !schedule.repeats, let last = schedule.frames.last { contentLayer.contents = frames[last] }
        }
        CATransaction.commit()
        setPlaying(isAnimating)
    }

    /// Pauses in place (the current frame stays) or resumes from it.
    private func setPlaying(_ playing: Bool) {
        let layer = contentLayer
        if playing, layer.speed == 0 {
            let paused = layer.timeOffset
            layer.speed = 1
            layer.timeOffset = 0
            layer.beginTime = 0
            layer.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) - paused
        } else if !playing, layer.speed != 0 {
            let now = layer.convertTime(CACurrentMediaTime(), from: nil)
            layer.speed = 0
            layer.timeOffset = now
        }
    }

    fileprivate func hover(_ inside: Bool) {
        hideHUD?.cancel()
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if inside {
            guard !overlayState.clickThrough else { return }
            hud.show(above: self, reduceMotion: reduceMotion)
        } else {
            // Grace period so the pointer can cross the gap between overlay and HUD.
            let work = DispatchWorkItem { [weak self] in self?.hud.hide(reduceMotion: reduceMotion) }
            hideHUD = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
        }
    }

    fileprivate func contextMenu() -> NSMenu {
        OverlayHUD.menu(for: overlayState) { [weak self] action in self?.onAction?(action) }
    }

    @objc private func didMove() {
        guard !isApplyingFrame else { return }
        moveSave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            onMoved?(frame)
        }
        moveSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }
}

@MainActor
private final class OverlayContentView: NSView {
    weak var panel: OverlayPanel?

    override var mouseDownCanMoveWindow: Bool { true }
    override var isOpaque: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self))
    }

    override func mouseEntered(with event: NSEvent) { panel?.hover(true) }
    override func mouseExited(with event: NSEvent) { panel?.hover(false) }
    override func menu(for event: NSEvent) -> NSMenu? { panel?.contextMenu() }
}

/// The glass pill shown above a hovered overlay. Quiet chrome: one symbol set at one size in the
/// secondary label colour, a faint surface step for toggles that are on, red only for Close.
@MainActor
private final class OverlayHUD: NSPanel {
    var onAction: ((OverlayAction) -> Void)?
    var onHover: ((Bool) -> Void)?
    weak var dragTarget: NSWindow?

    private static let buttonSize: CGFloat = 28
    private static let spacing: CGFloat = 4
    private static let padding: CGFloat = 6
    private static let gap: CGFloat = 8
    private var buttons: [OverlayAction: NSButton] = [:]

    init() {
        let count = CGFloat(OverlayAction.allCases.count + 1)  // + the move handle
        let width = count * Self.buttonSize + (count - 1) * Self.spacing + Self.padding * 2
        let height = Self.buttonSize + Self.padding * 2
        super.init(
            contentRect: CGRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        alphaValue = 0

        let glass = HUDBackground(frame: CGRect(x: 0, y: 0, width: width, height: height))
        glass.material = .hudWindow
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.wantsLayer = true
        glass.layer?.cornerRadius = height / 2
        glass.layer?.masksToBounds = true
        glass.onHover = { [weak self] inside in self?.onHover?(inside) }

        let move = MoveHandle()
        move.target = self
        configure(move, symbol: "arrow.up.and.down.and.arrow.left.and.right", label: "Move overlay")
        let stack = NSStackView(views: [move] + OverlayAction.allCases.map { action in
            let button = NSButton()
            button.target = self
            button.action = #selector(runAction(_:))
            button.tag = OverlayAction.allCases.firstIndex(of: action) ?? 0
            configure(button, symbol: Self.symbol(action, on: false), label: Self.label(action, on: false))
            if action == .close { button.contentTintColor = .systemRed }
            buttons[action] = button
            return button
        })
        stack.spacing = Self.spacing
        stack.edgeInsets = NSEdgeInsets(
            top: Self.padding, left: Self.padding, bottom: Self.padding, right: Self.padding)
        stack.frame = glass.bounds
        glass.addSubview(stack)
        contentView = glass
    }

    override var canBecomeKey: Bool { false }

    private func configure(_ button: NSButton, symbol: String, label: String) {
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.wantsLayer = true
        // Inner radius = outer radius (20) − padding (6).
        button.layer?.cornerRadius = Self.buttonSize / 2
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: Self.buttonSize),
            button.heightAnchor.constraint(equalToConstant: Self.buttonSize),
        ])
    }

    func update(_ appearance: OverlayAppearance) {
        for action in OverlayAction.allCases {
            guard let button = buttons[action] else { continue }
            let on = Self.isOn(action, appearance)
            button.image = NSImage(
                systemSymbolName: Self.symbol(action, on: on),
                accessibilityDescription: Self.label(action, on: on))?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
            button.toolTip = Self.label(action, on: on)
            button.setAccessibilityLabel(Self.label(action, on: on))
            let toggled = on && action != .togglePlayback
            button.layer?.backgroundColor = toggled
                ? NSColor.labelColor.withAlphaComponent(0.12).cgColor : nil
        }
    }

    func show(above overlay: NSWindow, reduceMotion: Bool) {
        if parent == nil { overlay.addChildWindow(self, ordered: .above) }
        let overlayFrame = overlay.frame
        let visible = overlay.screen?.visibleFrame ?? overlayFrame
        var origin = CGPoint(x: overlayFrame.midX - frame.width / 2, y: overlayFrame.maxY + Self.gap)
        if origin.y + frame.height > visible.maxY {
            origin.y = overlayFrame.minY - Self.gap - frame.height
        }
        origin.x = min(max(origin.x, visible.minX), visible.maxX - frame.width)
        setFrameOrigin(origin)
        orderFront(nil)
        fade(to: 1, reduceMotion: reduceMotion)
    }

    func hide(reduceMotion: Bool) {
        fade(to: 0, reduceMotion: reduceMotion)
    }

    private func fade(to alpha: CGFloat, reduceMotion: Bool) {
        guard !reduceMotion else {
            alphaValue = alpha
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            animator().alphaValue = alpha
        }
    }

    @objc private func runAction(_ sender: NSButton) {
        onAction?(OverlayAction.allCases[sender.tag])
    }

    fileprivate func beginDrag(with event: NSEvent) {
        dragTarget?.performDrag(with: event)
    }

    static func isOn(_ action: OverlayAction, _ appearance: OverlayAppearance) -> Bool {
        switch action {
        case .togglePlayback: appearance.isPlaying
        case .flip: appearance.flipHorizontal
        case .toggleQuickEdgeRemoval: appearance.removeBackground
        case .toggleClickThrough: appearance.clickThrough
        case .duplicate, .close: false
        }
    }

    static func symbol(_ action: OverlayAction, on: Bool) -> String {
        switch action {
        case .togglePlayback: on ? "pause.fill" : "play.fill"
        case .flip: "arrow.left.and.right.righttriangle.left.righttriangle.right"
        case .toggleQuickEdgeRemoval: "scissors"
        case .toggleClickThrough: "cursorarrow.rays"
        case .duplicate: "plus.square.on.square"
        case .close: "xmark"
        }
    }

    static func label(_ action: OverlayAction, on: Bool) -> String {
        switch action {
        case .togglePlayback: on ? "Pause animation" : "Play animation"
        case .flip: "Flip horizontally"
        case .toggleQuickEdgeRemoval: on ? "Disable quick edge removal" : "Quick edge removal"
        case .toggleClickThrough: on ? "Disable click-through" : "Enable click-through"
        case .duplicate: "Duplicate overlay"
        case .close: "Close overlay"
        }
    }

    /// The same actions as a context menu, so nothing depends on hovering.
    static func menu(
        for appearance: OverlayAppearance, perform: @escaping (OverlayAction) -> Void
    ) -> NSMenu {
        let menu = NSMenu()
        for action in OverlayAction.allCases {
            if action == .duplicate { menu.addItem(.separator()) }
            let item = ClosureMenuItem(title: label(action, on: isOn(action, appearance))) {
                perform(action)
            }
            if action == .flip || action == .toggleQuickEdgeRemoval {
                item.state = isOn(action, appearance) ? .on : .off
            }
            menu.addItem(item)
        }
        return menu
    }
}

@MainActor
private final class HUDBackground: NSVisualEffectView {
    var onHover: ((Bool) -> Void)?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self))
    }

    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
}

/// Dragging this handle moves the overlay, like v0.7.0's Move button.
@MainActor
private final class MoveHandle: NSButton {
    override func mouseDown(with event: NSEvent) {
        (window as? OverlayHUD)?.beginDrag(with: event)
    }
}

@MainActor
private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func run() { handler() }
}
