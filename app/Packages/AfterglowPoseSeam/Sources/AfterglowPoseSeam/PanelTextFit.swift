// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// How many lines a text needs in a settings-panel note, estimated without a renderer, so the
/// panel can give a note the room it needs at its full size instead of letting the view shrink the
/// type below the floor (lens-readable type is 60 panel pixels and up; a note never scales down).
/// The estimate is deliberately on the wide side: Latin letters are taken as 0.58 em, wide
/// scripts (CJK, kana, Hangul) as 1.0 em, spaces as 0.3 em, and a word that does not fit moves to
/// the next line. `Tools/check_settings_text_fit.py` runs the same arithmetic over every locale of
/// the string catalog, so a translation that would overflow its page fails a check on the host.
public enum PanelTextFit {
    public static let latinEm = 0.58
    public static let wideEm = 1.0
    public static let spaceEm = 0.3

    static func isWide(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x1100...0x11FF, 0x2E80...0xA4CF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFFEF, 0x20000...0x3FFFF: return true
        default: return false
        }
    }

    static func em(_ s: Unicode.Scalar) -> Double {
        if s == " " { return spaceEm }
        return isWide(s) ? wideEm : latinEm
    }

    /// Lines needed for `text` at `fontPixels` in a box `widthPixels` wide (at least 1). Greedy wrap:
    /// a token is a word of Latin letters or one wide character; a token that does not fit starts
    /// the next line; a word longer than a line is split across lines; "\n" starts a new line.
    public static func lines(for text: String, fontPixels: Double, widthPixels: Double) -> Int {
        let capacity = widthPixels / fontPixels
        guard capacity > 0 else { return 1 }
        var lineCount = 1
        var current = 0.0
        var pendingSpace = false
        var word = 0.0
        func place(_ w: Double) {
            let gap = (pendingSpace && current > 0) ? spaceEm : 0
            pendingSpace = false
            if current > 0, current + gap + w > capacity {
                lineCount += 1
                current = 0
                place(w)
                return
            }
            if w > capacity {
                let extra = Int((w / capacity).rounded(.up)) - 1
                lineCount += extra
                current = w - Double(extra) * capacity
            } else {
                current += gap + w
            }
        }
        func flushWord() { if word > 0 { place(word); word = 0 } }
        for scalar in text.unicodeScalars {
            if scalar == "\n" { flushWord(); lineCount += 1; current = 0; pendingSpace = false }
            else if scalar == " " { flushWord(); pendingSpace = true }
            else if isWide(scalar) { flushWord(); place(wideEm) }
            else { word += latinEm }
        }
        flushWord()
        return lineCount
    }

    /// Height in panel pixels for `lineCount` lines of `fontPixels`: 1.25 line spacing plus padding.
    public static func height(lines lineCount: Int, fontPixels: Double) -> Double {
        Double(lineCount) * fontPixels * 1.25 + 12
    }
}
