import AppKit
import SwiftUI

/// Wraps a pane's terminal and, when open, puts that pane's browser to the
/// right of it with a draggable divider. The terminal always sits in the same
/// structural position so toggling the browser never rebuilds the terminal
/// view (which would drop focus and view state).
struct FloatPaneWithBrowser<Terminal: View>: View {
    @ObservedObject private var slot: FloatBrowserSlot
    private let terminal: Terminal

    private static var dividerWidth: CGFloat { 5 }
    private static var minRatio: Double { 0.15 }
    private static var maxRatio: Double { 0.85 }

    init(paneID: String, @ViewBuilder terminal: () -> Terminal) {
        self._slot = ObservedObject(wrappedValue: FloatBrowserStore.shared.slot(for: paneID))
        self.terminal = terminal()
    }

    var body: some View {
        GeometryReader { geometry in
            let showsBrowser = slot.isVisible && slot.model != nil
            let total = geometry.size.width
            let browserWidth = showsBrowser ? max(0, (total - Self.dividerWidth) * slot.ratio) : 0
            let terminalWidth = showsBrowser ? total - Self.dividerWidth - browserWidth : total

            HStack(spacing: 0) {
                terminal
                    .frame(width: terminalWidth)
                if showsBrowser, let model = slot.model {
                    divider(total: total)
                    FloatBrowserView(model: model)
                        .frame(width: browserWidth)
                }
            }
            .coordinateSpace(name: slot.paneID)
        }
    }

    private func divider(total: CGFloat) -> some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(width: 1)
            .frame(width: Self.dividerWidth)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .gesture(DragGesture(coordinateSpace: .named(slot.paneID)).onChanged { value in
                guard total > 0 else { return }
                let ratio = 1 - Double(value.location.x / total)
                slot.ratio = min(max(ratio, Self.minRatio), Self.maxRatio)
            })
            .onTapGesture(count: 2) { slot.ratio = 0.5 }
            .help("드래그해서 크기 조절 · 더블클릭으로 반반")
    }
}
