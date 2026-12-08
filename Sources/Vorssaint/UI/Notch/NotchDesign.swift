// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import SwiftUI

/// The island's design language, in one place.
///
/// The direction is Apple's own: the Dynamic Island on a dark, borderless
/// surface. Hierarchy comes from type weight and white at a few fixed
/// strengths, not from borders; color is spent only on state (a mode that is
/// on, a battery that is low); every rounded shape is continuous and nests
/// concentrically inside the one around it; motion is a small family of
/// springs, so everything in the island moves with one hand.
///
/// New views should reach for these tokens instead of literal numbers, so a
/// later change of taste is one edit here.
enum NotchDesign {
    // MARK: Spacing, on a 4-point grid

    enum Space {
        static let hairline: CGFloat = 2
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
        static let xl: CGFloat = 20
    }

    // MARK: Corners

    /// Concentric radii: each level is the one outside it minus the padding
    /// between them, so corners stay parallel instead of pinching. The island
    /// itself reaches 28 points open (`NotchLayout.surfaceRadius`).
    enum Radius {
        static let island: CGFloat = 28
        /// A card inset 8 points from the island's edge.
        static let card: CGFloat = 20
        /// A tile or segmented control inside a card.
        static let tile: CGFloat = 14
        /// A control inside a tile: a button, a field.
        static let control: CGFloat = 10
        /// A chip or badge.
        static let chip: CGFloat = 7

        /// The radius that sits concentrically inside `outer` with `inset` between them.
        static func concentric(_ outer: CGFloat, inset: CGFloat) -> CGFloat { max(0, outer - inset) }
    }

    // MARK: Type

    /// SF Pro at a short, deliberate scale. Numbers that change in place use
    /// SF Pro Rounded with tabular digits so they never jitter.
    enum Typeface {
        static let title = Font.system(size: 15, weight: .semibold)
        static let headline = Font.system(size: 13, weight: .semibold)
        static let body = Font.system(size: 12, weight: .medium)
        static let callout = Font.system(size: 11.5, weight: .medium)
        static let caption = Font.system(size: 10.5, weight: .medium)
        static let micro = Font.system(size: 9, weight: .semibold)

        static func numeric(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
            .system(size: size, weight: weight, design: .rounded).monospacedDigit()
        }

        static func glyph(_ size: CGFloat, weight: Font.Weight = .medium) -> Font {
            .system(size: size, weight: weight)
        }
    }

    // MARK: Ink

    /// White at fixed strengths over the island's black or glass. Four levels
    /// of text and three of fill are all the island needs.
    enum Ink {
        static let primary = Color.white.opacity(0.96)
        static let secondary = Color.white.opacity(0.64)
        static let tertiary = Color.white.opacity(0.40)
        static let quaternary = Color.white.opacity(0.22)

        /// A resting control or track.
        static let fill = Color.white.opacity(0.08)
        /// A control under the pointer, or a raised card.
        static let fillRaised = Color.white.opacity(0.12)
        /// A selected control that is not tinted.
        static let fillSelected = Color.white.opacity(0.20)
        /// The hairline that separates a card from the island, at the top edge only.
        static let rim = Color.white.opacity(0.10)
    }

    // MARK: Color for state

    /// Apple's dark-appearance system colors, so the island reads as part of
    /// macOS. Use them for state, never for decoration.
    enum Accent {
        /// Marvin's violet and its warm partner, tuned for the island's black.
        static let violet = Color(.sRGB, red: 0.55, green: 0.45, blue: 1.00, opacity: 1)
        static let glow = Color(.sRGB, red: 1.00, green: 0.48, blue: 0.70, opacity: 1)
        static let blue = Color(.sRGB, red: 0.04, green: 0.52, blue: 1.00, opacity: 1)
        static let indigo = Color(.sRGB, red: 0.37, green: 0.36, blue: 0.90, opacity: 1)
        static let teal = Color(.sRGB, red: 0.25, green: 0.78, blue: 0.88, opacity: 1)
        static let mint = Color(.sRGB, red: 0.39, green: 0.90, blue: 0.80, opacity: 1)
        static let green = Color(.sRGB, red: 0.19, green: 0.82, blue: 0.35, opacity: 1)
        static let yellow = Color(.sRGB, red: 1.00, green: 0.84, blue: 0.04, opacity: 1)
        static let orange = Color(.sRGB, red: 1.00, green: 0.62, blue: 0.04, opacity: 1)
        static let red = Color(.sRGB, red: 1.00, green: 0.27, blue: 0.23, opacity: 1)

        /// A battery reading's color, as the system's battery widget draws it.
        static func battery(_ percent: Int, charging: Bool) -> Color {
            if charging { return green }
            if percent <= 10 { return red }
            if percent <= 20 { return orange }
            return green
        }
    }

    // MARK: Motion

    /// Four springs. `snappy` for anything the pointer drives, `bouncy` for
    /// things that arrive, `smooth` for things that change in place and
    /// `quick` for fades. Reduce Motion turns each into no animation.
    enum Motion {
        static let snappy = Animation.spring(duration: 0.30, bounce: 0.15)
        static let bouncy = Animation.spring(duration: 0.46, bounce: 0.30)
        static let smooth = Animation.spring(duration: 0.38, bounce: 0)
        static let quick = Animation.easeOut(duration: 0.16)

        static func resolve(_ animation: Animation, reduceMotion: Bool) -> Animation? {
            reduceMotion ? nil : animation
        }
    }
}

// MARK: - Shared pieces built on the tokens

extension View {
    /// A card on the island: the island's own card surface (Liquid Glass
    /// where that is on) with a hairline rim along its upper edge only, the
    /// way light catches a lip of glass. Every page's cards share it.
    func notchCard(cornerRadius: CGFloat = NotchDesign.Radius.tile) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return modifier(NotchControlSurface(cornerRadius: cornerRadius, interactive: false))
            .overlay {
                shape.strokeBorder(
                    LinearGradient(colors: [NotchDesign.Ink.rim, .clear], startPoint: .top, endPoint: .center),
                    lineWidth: 0.75)
                .allowsHitTesting(false)
            }
    }
}

/// A battery reading as a ring, the way the system's Batteries widget draws one.
struct NotchBatteryRing: View {
    /// 0...100, or anything outside it for no reading.
    let percent: Int
    var charging = false
    var diameter: CGFloat = 44
    var lineWidth: CGFloat = 4
    /// A glyph inside the ring; nil puts the percentage there instead.
    var symbol: String? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var known: Bool { (0...100).contains(percent) }
    private var fraction: Double { known ? Double(percent) / 100 : 0 }
    private var tint: Color { NotchDesign.Accent.battery(percent, charging: charging) }

    var body: some View {
        ZStack {
            Circle()
                .stroke(NotchDesign.Ink.fill, lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(NotchDesign.Motion.resolve(NotchDesign.Motion.smooth, reduceMotion: reduceMotion),
                           value: fraction)
            if let symbol {
                Image(systemName: symbol)
                    .font(NotchDesign.Typeface.glyph(diameter * 0.36))
                    .foregroundStyle(known ? NotchDesign.Ink.primary : NotchDesign.Ink.tertiary)
            } else {
                Text(known ? "\(percent)" : "–")
                    .font(NotchDesign.Typeface.numeric(diameter * 0.3))
                    .foregroundStyle(NotchDesign.Ink.primary)
                    .contentTransition(.numericText())
            }
            if charging {
                Image(systemName: "bolt.fill")
                    .font(.system(size: max(7, diameter * 0.2), weight: .bold))
                    .foregroundStyle(.black)
                    .padding(max(2, diameter * 0.05))
                    .background(NotchDesign.Accent.green, in: Circle())
                    .offset(x: diameter * 0.36, y: -diameter * 0.36)
            }
        }
        .frame(width: diameter, height: diameter)
        .accessibilityElement(children: .ignore)
        .accessibilityValue(known ? "\(percent)%" : "")
    }
}
