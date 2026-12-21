// FineTune/Views/Components/PopupTooltip.swift
import AppKit
import SwiftUI

enum FTTooltip {
    static let prefersChinese: Bool = {
        Locale.preferredLanguages.contains { $0.lowercased().hasPrefix("zh") }
    }()

    static func text(_ zh: String, _ en: String) -> String {
        prefersChinese ? zh : en
    }
}

extension View {
    /// Displays a crisp, non-activating floating tooltip pill after a brief hover,
    /// working reliably inside non-activating `LSUIElement` menu-bar panels (`NSPanel`).
    func popupTooltip(_ text: String) -> some View {
        background(PopupTooltipRepresentable(text: text))
    }

    /// Bilingual convenience overload (shows concise Chinese when the user's macOS
    /// preferred languages include Chinese, otherwise concise English).
    func popupTooltip(_ zh: String, _ en: String) -> some View {
        background(PopupTooltipRepresentable(text: FTTooltip.text(zh, en)))
    }
}

// MARK: - Floating Non-Activating Tooltip Panel Controller

@MainActor
final class PopupTooltipController {
    static let shared = PopupTooltipController()

    private var panel: NSPanel?
    private var effectView: NSVisualEffectView?
    private var labelField: NSTextField?
    private weak var activeAnchorView: NSView?
    private var showTask: Task<Void, Never>?
    private var eventMonitor: Any?
    private var observers: [NSObjectProtocol] = []

    private init() {
        let nc = NotificationCenter.default
        observers.append(
            nc.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    PopupTooltipController.shared.hideImmediately()
                }
            }
        )
        observers.append(
            nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    PopupTooltipController.shared.hideImmediately()
                }
            }
        )
    }

    func scheduleShow(text: String, for anchorView: NSView) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            cancelOrHide(for: anchorView)
            return
        }

        showTask?.cancel()
        panel?.orderOut(nil)
        activeAnchorView = anchorView
        installEventMonitorIfNeeded()

        showTask = Task { @MainActor [weak self, weak anchorView] in
            try? await Task.sleep(for: .milliseconds(320))
            guard !Task.isCancelled,
                  let self,
                  let anchorView,
                  self.activeAnchorView === anchorView,
                  let win = anchorView.window,
                  win.isVisible else {
                return
            }

            let mouseScreen = NSEvent.mouseLocation
            let mouseInWindow = win.convertPoint(fromScreen: mouseScreen)
            let mouseInView = anchorView.convert(mouseInWindow, from: nil)
            guard anchorView.bounds.insetBy(dx: -1.5, dy: -1.5).contains(mouseInView) else {
                return
            }

            self.presentPanel(text: trimmed, anchorView: anchorView, anchorWindow: win)
        }
    }

    func updateTextIfActive(_ text: String, for anchorView: NSView) {
        guard activeAnchorView === anchorView else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            hideImmediately()
            return
        }
        if let panel, panel.isVisible, let win = anchorView.window, win.isVisible {
            presentPanel(text: trimmed, anchorView: anchorView, anchorWindow: win)
        }
    }

    func cancelOrHide(for anchorView: NSView) {
        guard activeAnchorView === anchorView else { return }
        hideImmediately()
    }

    func hideImmediately() {
        showTask?.cancel()
        showTask = nil
        activeAnchorView = nil
        panel?.orderOut(nil)
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }

    private func installEventMonitorIfNeeded() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown]
        ) { event in
            MainActor.assumeIsolated {
                PopupTooltipController.shared.hideImmediately()
            }
            return event
        }
    }

    private func ensurePanel() -> (NSPanel, NSVisualEffectView, NSTextField) {
        if let panel, let effectView, let labelField {
            return (panel, effectView, labelField)
        }

        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 24),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]

        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 6
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 0.5
        effect.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.4).cgColor

        let label = NSTextField(labelWithString: "")
        label.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.backgroundColor = .clear
        label.isBezeled = false
        label.isEditable = false

        effect.addSubview(label)
        p.contentView = effect

        self.panel = p
        self.effectView = effect
        self.labelField = label
        return (p, effect, label)
    }

    private func presentPanel(text: String, anchorView: NSView, anchorWindow: NSWindow) {
        let (p, effect, label) = ensurePanel()
        p.appearance = anchorWindow.effectiveAppearance
        p.level = NSWindow.Level(
            rawValue: max(anchorWindow.level.rawValue + 1, NSWindow.Level.popUpMenu.rawValue + 1)
        )
        effect.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.4).cgColor

        label.stringValue = text
        let textSize = label.sizeThatFits(NSSize(width: 280, height: 24))
        let hPad: CGFloat = 9
        let vPad: CGFloat = 4.5
        let width = ceil(min(max(textSize.width + hPad * 2, 34), 300))
        let height = ceil(textSize.height + vPad * 2)

        effect.frame = NSRect(x: 0, y: 0, width: width, height: height)
        label.frame = NSRect(
            x: hPad,
            y: floor((height - textSize.height) / 2),
            width: width - hPad * 2,
            height: ceil(textSize.height)
        )

        let rectInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let anchorScreen = anchorWindow.convertToScreen(rectInWindow)
        let visibleScreen = (anchorWindow.screen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var originX = round(anchorScreen.midX - width / 2)
        originX = max(visibleScreen.minX + 6, min(originX, visibleScreen.maxX - width - 6))

        var originY = round(anchorScreen.minY - height - 6)
        if originY < visibleScreen.minY + 6 {
            originY = round(anchorScreen.maxY + 6)
        }

        p.setFrame(NSRect(x: originX, y: originY, width: width, height: height), display: true)
        p.orderFrontRegardless()
    }
}

// MARK: - AppKit NSTrackingArea Bridge (.activeAlways for Non-Activating NSPanel)

private struct PopupTooltipRepresentable: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> PopupTooltipTrackingView {
        let view = PopupTooltipTrackingView()
        view.tooltipText = text
        return view
    }

    func updateNSView(_ nsView: PopupTooltipTrackingView, context: Context) {
        nsView.tooltipText = text
    }

    static func dismantleNSView(_ nsView: PopupTooltipTrackingView, coordinator: ()) {
        PopupTooltipController.shared.cancelOrHide(for: nsView)
    }
}

@MainActor
private final class PopupTooltipTrackingView: NSView {
    var tooltipText: String = "" {
        didSet {
            if tooltipText != oldValue {
                PopupTooltipController.shared.updateTextIfActive(tooltipText, for: self)
            }
        }
    }

    private var trackingAreaRef: NSTrackingArea?

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .inVisibleRect, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !tooltipText.isEmpty else { return }
        PopupTooltipController.shared.scheduleShow(text: tooltipText, for: self)
    }

    override func mouseExited(with event: NSEvent) {
        PopupTooltipController.shared.cancelOrHide(for: self)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            PopupTooltipController.shared.cancelOrHide(for: self)
        }
        super.viewWillMove(toWindow: newWindow)
    }
}
