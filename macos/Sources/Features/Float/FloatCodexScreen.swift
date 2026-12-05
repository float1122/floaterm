import Foundation
import GhosttyKit

extension Ghostty.SurfaceView {
    /// The viewport and the active (bottom) screen, read from the terminal right now: no cache, so nothing
    /// typed or drawn since a cached read can slip between the check and the send. They differ while the
    /// viewport shows scrollback. nil when the pane has no terminal to read. Main thread only.
    func floatFreshScreens() -> (viewport: String, active: String)? {
        #if DEBUG
        // Model-free automation fixtures have no terminal; their fixed screen is the whole truth.
        if surface == nil, FloatTerm.isUnitTestHost {
            let text = cachedVisibleContents.get()
            return (text, text)
        }
        #endif
        guard let surface,
              let viewport = Self.floatReadNow(surface, GHOSTTY_POINT_VIEWPORT),
              let active = Self.floatReadNow(surface, GHOSTTY_POINT_ACTIVE) else { return nil }
        return (viewport, active)
    }

    private static func floatReadNow(_ surface: ghostty_surface_t, _ tag: ghostty_point_tag_e) -> String? {
        var text = ghostty_text_s()
        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(tag: tag, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
            bottom_right: ghostty_point_s(tag: tag, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0),
            rectangle: false)
        guard ghostty_surface_read_text(surface, selection, &text) else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }
        return String(cString: text.text)
    }
}
