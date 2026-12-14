// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import SwiftUI

/// Marvin's own accent: an electric violet in place of the system accent, so
/// every highlight, toggle and selection reads as Marvin rather than macOS.
extension NSColor {
    static let marvin = NSColor(name: NSColor.Name("MarvinViolet")) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return dark
            ? NSColor(srgbRed: 0.55, green: 0.45, blue: 1.00, alpha: 1)   // #8C73FF
            : NSColor(srgbRed: 0.42, green: 0.28, blue: 0.96, alpha: 1)   // #6B47F5
    }

    /// Warm second accent for live, recording and "something is happening" states.
    static let marvinGlow = NSColor(name: NSColor.Name("MarvinGlow")) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return dark
            ? NSColor(srgbRed: 1.00, green: 0.48, blue: 0.70, alpha: 1)   // #FF7AB3
            : NSColor(srgbRed: 0.90, green: 0.27, blue: 0.55, alpha: 1)   // #E6458C
    }
}

extension ShapeStyle where Self == Color {
    /// Marvin's violet. Use it wherever SwiftUI would reach for `.marvin`.
    static var marvin: Color { Color(nsColor: .marvin) }
    static var marvinGlow: Color { Color(nsColor: .marvinGlow) }
}
