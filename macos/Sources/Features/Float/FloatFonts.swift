import AppKit

/// Installed font families for the Settings pickers, computed once.
enum FloatFontCatalog {
    /// Fixed-pitch families (for the Latin/monospace font).
    static let monospaced: [String] = families { $0.isFixedPitch }

    /// Families with Hangul syllables (U+AC00), for the Hangul font.
    static let hangul: [String] = families { $0.coveredCharacterSet.contains(Unicode.Scalar(UInt32(0xAC00))!) }

    private static func families(_ keep: (NSFont) -> Bool) -> [String] {
        NSFontManager.shared.availableFontFamilies
            .filter { family in
                let descriptor = NSFontDescriptor(fontAttributes: [.family: family])
                guard let font = NSFont(descriptor: descriptor, size: 12) else { return false }
                return keep(font)
            }
            .sorted()
    }
}
