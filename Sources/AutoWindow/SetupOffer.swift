import AppKit
import SwiftUI

/// A small note under the menu bar, offered when the monitors change to a set a snapshot was saved with:
/// "Restore Office Setup?" One click restores it; it goes away by itself after 20 seconds. It never takes focus.
@MainActor
enum SetupOffer {
    private static var panel: NSPanel?
    private static var timeout: DispatchWorkItem?

    static func show(name: String, restore: @escaping () -> Void) {
        hide()
        guard let screen = NSScreen.main else { return }
        // Closed on the next turn of the run loop: releasing a panel while its own button is still handling the click can crash.
        let view = OfferView(name: name,
                             restore: { DispatchQueue.main.async { MainActor.assumeIsolated { hide(); restore() } } },
                             dismiss: { DispatchQueue.main.async { MainActor.assumeIsolated { hide() } } })
        let host = NSHostingView(rootView: view)
        let size = host.fittingSize
        let visible = screen.visibleFrame
        let frame = NSRect(x: visible.maxX - size.width - 12, y: visible.maxY - size.height - 8, width: size.width, height: size.height)
        let p = NSPanel(contentRect: frame, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = .statusBar
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        p.contentView = host
        p.orderFrontRegardless()
        panel = p
        let work = DispatchWorkItem { MainActor.assumeIsolated { hide() } }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: work)
    }

    static func hide() {
        timeout?.cancel()
        timeout = nil
        panel?.orderOut(nil)
        panel = nil
    }

    private struct OfferView: View {
        let name: String
        let restore: () -> Void
        let dismiss: () -> Void

        var body: some View {
            HStack(spacing: 10) {
                Image(systemName: "macwindow.on.rectangle").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Monitors changed").font(.caption).foregroundStyle(.secondary)
                    Text("Restore \u{201C}\(name)\u{201D}?").font(.body.weight(.medium)).lineLimit(1)
                }
                Button("Restore", action: restore).keyboardShortcut(.defaultAction).controlSize(.small)
                Button(action: dismiss) { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).foregroundStyle(.secondary).help("Not now")
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .fixedSize()
        }
    }
}
