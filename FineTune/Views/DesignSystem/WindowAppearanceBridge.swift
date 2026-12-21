// FineTune/Views/DesignSystem/WindowAppearanceBridge.swift
import SwiftUI
import AppKit

/// Bridges a SwiftUI body's resolved `NSAppearance?` to its host `NSWindow`'s
/// `.appearance` property. Insert as an invisible (`.frame(width: 0, height: 0)`)
/// background or overlay in views that own a window's appearance.
struct WindowAppearanceBridge: NSViewRepresentable {
    let appearance: NSAppearance?

    func makeNSView(context: Context) -> WindowAppearanceTrackerView {
        WindowAppearanceTrackerView()
    }

    func updateNSView(_ nsView: WindowAppearanceTrackerView, context: Context) {
        nsView.desiredAppearance = appearance
    }
}

final class WindowAppearanceTrackerView: NSView {
    var desiredAppearance: NSAppearance? {
        didSet { applyAppearance() }
    }
    private var appearanceObservation: NSKeyValueObservation?

    private func applyAppearance() {
        window?.appearance = desiredAppearance ?? NSApp.effectiveAppearance
        window?.allowsToolTipsWhenApplicationIsInactive = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyAppearance()
        appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, self.desiredAppearance == nil else { return }
                self.applyAppearance()
            }
        }
    }
}

// MARK: - Environment

private struct AppearancePreferenceKey: EnvironmentKey {
    static let defaultValue: AppearancePreference = .system
}

extension EnvironmentValues {
    var appearancePreference: AppearancePreference {
        get { self[AppearancePreferenceKey.self] }
        set { self[AppearancePreferenceKey.self] = newValue }
    }
}
