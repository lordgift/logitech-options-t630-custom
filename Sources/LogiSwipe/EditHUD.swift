import AppKit
import SwiftUI

/// Shows "Copied", "Pasted" or "Cut" by the pointer when a click or gesture presses ⌘C, ⌘V or ⌘X,
/// since pressing a shortcut otherwise gives no sign it happened. A new one replaces the one showing.
final class EditHUD {
    static let shared = EditHUD()

    private var panel: NSPanel?
    private var shown = 0  // counts shows, so an old fade-out doesn't hide a newer one
    /// Seconds the HUD stays, and fades in and out.
    private static let stay = 0.9, fadeIn = 0.12, fadeOut = 0.25
    /// From the pointer's tip to the HUD's corner, so it doesn't cover the pointer.
    private static let offset = CGSize(width: 14, height: 22)

    /// Call after the shortcut is posted. Shows on the next pass of the main run loop, so the event tap
    /// or HID callback that performed the action returns first.
    func show(_ action: GestureAction) {
        guard Settings.shared.editHUD, let label = Self.label(action) else { return }
        DispatchQueue.main.async { self.present(label) }
    }

    private static func label(_ action: GestureAction) -> (title: String, symbol: String)? {
        switch action {
        case .cut: ("Cut", "scissors")
        case .copy: ("Copied", "doc.on.doc")
        case .paste: ("Pasted", "doc.on.clipboard")
        default: nil
        }
    }

    private func present(_ label: (title: String, symbol: String)) {
        let pointer = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(pointer, $0.frame, false) }) ?? NSScreen.main
        else { return }
        let panel = self.panel ?? HUD.makePanel()
        self.panel = panel

        let content = NSHostingView(rootView: EditToast(title: label.title, symbol: label.symbol))
        let size = content.fittingSize
        content.frame = NSRect(origin: .zero, size: size)
        if #available(macOS 26, *) {
            panel.contentView = content  // the toast draws its own glass, so it can scale in
        } else {
            panel.contentView = HUD.background(for: content, cornerRadius: size.height / 2)
        }
        panel.setFrame(NSRect(origin: Self.origin(for: size, pointer: pointer, in: screen.visibleFrame), size: size),
                       display: true)

        // Fades in from where it is: from nothing, or back up from a fade-out under way.
        if !panel.isVisible { panel.alphaValue = 0 }
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = Self.fadeIn; panel.animator().alphaValue = 1 }

        shown += 1
        let shown = shown
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.stay) { [weak self] in
            guard self?.shown == shown else { return }
            NSAnimationContext.runAnimationGroup({ $0.duration = Self.fadeOut; panel.animator().alphaValue = 0 }) {
                if self?.shown == shown { panel.orderOut(nil) }
            }
        }
    }

    /// Below and right of the pointer, flipped to its left or above it near the screen's edge, and kept on `area`.
    private static func origin(for size: CGSize, pointer: CGPoint, in area: CGRect) -> CGPoint {
        var x = pointer.x + offset.width, y = pointer.y - offset.height - size.height
        if x + size.width > area.maxX { x = pointer.x - offset.width - size.width }
        if y < area.minY { y = pointer.y + offset.height }
        return CGPoint(x: min(max(x, area.minX), area.maxX - size.width),
                       y: min(max(y, area.minY), area.maxY - size.height))
    }
}

/// An icon and a word on a capsule of Liquid Glass, scaling in as it appears. Before macOS 26 the
/// panel puts it on a blurred background instead, and it only fades.
private struct EditToast: View {
    let title: String, symbol: String
    @State private var scale: Double

    init(title: String, symbol: String) {
        self.title = title
        self.symbol = symbol
        // Starts small, so a toast replacing one on screen doesn't show at full size first.
        if #available(macOS 26, *) { _scale = State(initialValue: 0.8) } else { _scale = State(initialValue: 1) }
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol)
            Text(title)
        }
        .font(.system(size: 14, weight: .semibold))
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .modifier(Glass())
        .scaleEffect(scale)
        .onAppear {
            withAnimation(.spring(response: 0.25, dampingFraction: 0.65)) { scale = 1 }
        }
    }

    private struct Glass: ViewModifier {
        func body(content: Content) -> some View {
            if #available(macOS 26, *) {
                // Room around the capsule for the glass's edge and shadow.
                content.glassEffect(.regular, in: .capsule).padding(6)
            } else {
                content
            }
        }
    }
}
