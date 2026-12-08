// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import SwiftUI

/// The headphones page, laid out the way Control Center lays out AirPods:
/// battery on the left as rings, noise control as three large tiles that
/// light up in the mode's own color, the ambient level beneath them, and the
/// headset's extras as toggles along the bottom. The top row only names the
/// headset, so nothing there is cut short beside the camera.
struct NotchHeadphonesView: View {
    let size: CGSize
    @ObservedObject private var headphones = SonyHeadphonesService.shared
    @ObservedObject private var l10n = L10n.shared
    @State private var showingEqualizer = false
    @Environment(\.notchSettingsPreview) private var preview
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var text: NotchHeadphonesStrings { FeatureStrings.notchHeadphones(l10n.language) }
    private var locale: Locale { l10n.language.formattingLocale() }
    private typealias Design = NotchDesign

    var body: some View {
        Group {
            if preview {
                connectedBody(.preview)
            } else if headphones.connectionState == .connected {
                connectedBody(.live(headphones))
                    .notchBand(leading: { bandLeading }, trailing: { bandTrailing })
            } else {
                SonyHeadphonesStatusView(
                    name: headphones.deviceName,
                    message: statusMessage,
                    connecting: headphones.connectionState == .connecting,
                    connectTitle: text.connect,
                    connect: { NotchService.shared.perform { SonyHeadphonesService.shared.connect() } })
            }
        }
        .frame(width: size.width, height: size.height, alignment: .top)
        .onChange(of: showingEqualizer) { _, showing in
            guard !preview else { return }
            NotchService.shared.setPageLayer(.headphones, close: showing ? closeEqualizer : nil)
        }
        .onChange(of: headphones.connectionState) { _, state in
            if state != .connected && showingEqualizer { showingEqualizer = false }
        }
        .onDisappear {
            if !preview { NotchService.shared.setPageLayer(.headphones, close: nil) }
        }
    }

    private var statusMessage: String {
        if headphones.connectionState == .connecting { return text.connecting }
        if let error = headphones.errorMessage, !error.isEmpty { return error }
        return text.notConnected
    }

    // MARK: Top row

    /// Only the headset's name, and its codec where there is room. Battery
    /// lives on the page, where it reads at a glance instead of being cut off.
    private var bandLeading: some View {
        let name = headphones.deviceName.isEmpty ? text.title : headphones.deviceName
        return ViewThatFits(in: .horizontal) {
            bandName(name, codec: headphones.codec)
            bandName(name, codec: "")
        }
        .help([headphones.deviceName, headphones.firmware].filter { !$0.isEmpty }.joined(separator: " · "))
    }

    private func bandName(_ name: String, codec: String) -> some View {
        HStack(spacing: Design.Space.s - 2) {
            Image(systemName: "headphones")
                .font(Design.Typeface.glyph(12, weight: .semibold))
                .foregroundStyle(Design.Ink.secondary)
            Text(name)
                .font(Design.Typeface.headline)
                .foregroundStyle(Design.Ink.primary)
                .lineLimit(1)
                .truncationMode(.middle)
            if !codec.isEmpty {
                Text(codec)
                    .font(Design.Typeface.micro)
                    .tracking(0.4)
                    .foregroundStyle(Design.Ink.secondary)
                    .padding(.horizontal, 5)
                    .frame(height: 16)
                    .background(Design.Ink.fill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .fixedSize()
            }
        }
        .padding(.horizontal, 4)
    }

    private var bandTrailing: some View {
        HStack(spacing: Design.Space.xs) {
            if headphones.supportsEqualizer {
                NotchIconButton(
                    symbol: showingEqualizer ? "xmark" : "slider.vertical.3",
                    title: showingEqualizer ? l10n.s.menuClose : text.equalizer,
                    selected: showingEqualizer,
                    action: toggleEqualizer
                )
            }
            NotchIconButton(symbol: "power", title: text.disconnect) {
                headphones.disconnect()
            }
        }
    }

    // MARK: Page

    @ViewBuilder
    private func connectedBody(_ reading: SonyHeadphonesReading) -> some View {
        if showingEqualizer && reading.supportsEqualizer && !reading.isPreview {
            equalizerBody
                .transition(.blurReplace)
        } else {
            let showsExtras = !reading.isPreview && hasSecondaryControls && size.height >= 140
            VStack(spacing: Design.Space.m - 2) {
                HStack(alignment: .top, spacing: Design.Space.m - 2) {
                    SonyBatteryCard(reading: reading, text: text, locale: locale)
                    VStack(spacing: Design.Space.s) {
                        SonyNoiseControl(selection: reading.mode, text: text) { selected in
                            if !reading.isPreview { headphones.setMode(selected) }
                        }
                        ambientRow(reading)
                    }
                    .frame(maxWidth: .infinity)
                }
                .frame(height: 100)
                if showsExtras {
                    extrasRow
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .transition(.blurReplace)
        }
    }

    private func ambientRow(_ reading: SonyHeadphonesReading) -> some View {
        let active = reading.mode == .ambientSound
        let tint = SonyAmbientMode.ambientSound.accent
        return HStack(spacing: Design.Space.s) {
            Image(systemName: "ear")
                .font(Design.Typeface.glyph(11, weight: .semibold))
                .foregroundStyle(Design.Ink.secondary)
                .frame(width: 14)
            NotchLevelSlider(
                value: Binding(
                    get: { Double(reading.ambientLevel) },
                    set: { value in if !reading.isPreview { headphones.setLevel(Int(value.rounded()), final: false) } }
                ),
                label: text.level,
                range: 1...Double(max(reading.maxLevel, 2)),
                tint: tint,
                trackThickness: 6,
                onEditingChanged: { editing in
                    if !reading.isPreview, !editing { headphones.setLevel(headphones.ambientLevel, final: true) }
                }
            )
            .frame(height: 22)
            Text("\(reading.ambientLevel)")
                .font(Design.Typeface.numeric(11.5))
                .foregroundStyle(Design.Ink.primary)
                .contentTransition(.numericText())
                .frame(width: 20, alignment: .trailing)
            SonyRoundToggle(symbol: "waveform.and.person.filled",
                            title: text.focusOnVoice,
                            active: reading.focusOnVoice,
                            tint: tint,
                            diameter: 26) {
                if !reading.isPreview { headphones.setFocusOnVoice(!reading.focusOnVoice) }
            }
        }
        .padding(.leading, Design.Space.s + 2)
        .padding(.trailing, Design.Space.xs)
        .frame(height: 34)
        .notchCard(cornerRadius: Design.Radius.tile + 3)
        .disabled(!active || reading.isPreview)
        .opacity(active ? 1 : 0.38)
        .saturation(active ? 1 : 0)
        .animation(Design.Motion.resolve(Design.Motion.smooth, reduceMotion: reduceMotion), value: active)
        .accessibilityElement(children: .contain)
    }

    private var hasSecondaryControls: Bool {
        headphones.hasSpeakToChat || headphones.hasDsee || headphones.hasAdaptiveVolume || headphones.hasAutoPowerOff
    }

    private var extrasRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Design.Space.s - 2) {
                if headphones.hasSpeakToChat {
                    SonyFeaturePill(symbol: headphones.speakToChat ? "person.wave.2.fill" : "person.wave.2",
                                    title: text.speakToChat, active: headphones.speakToChat,
                                    tint: Design.Accent.teal) {
                        headphones.setSpeakToChat(!headphones.speakToChat)
                    }
                }
                if headphones.hasDsee {
                    SonyFeaturePill(symbol: "waveform.badge.plus", title: text.dsee, active: headphones.dsee,
                                    tint: Design.Accent.orange) {
                        headphones.setDsee(!headphones.dsee)
                    }
                }
                if headphones.hasAdaptiveVolume {
                    SonyFeaturePill(symbol: "speaker.wave.2.bubble.fill", title: text.adaptiveVolume,
                                    active: headphones.adaptiveVolume, tint: Design.Accent.violet) {
                        headphones.setAdaptiveVolume(!headphones.adaptiveVolume)
                    }
                }
                if headphones.hasAutoPowerOff {
                    autoPowerOffMenu
                }
            }
            .padding(.horizontal, 1)
        }
        .frame(height: 30)
        .sonyEdgeFade()
    }

    private var autoPowerOffMenu: some View {
        let current = SonyAutoPowerOff(rawValue: headphones.autoPowerOff) ?? .off
        let items = SonyAutoPowerOff.allCases.map { option in
            NotchMenuItem(title: option.title(text, locale: locale), checked: option == current) {
                headphones.setAutoPowerOff(option.rawValue)
            }
        }
        return NotchMenuButton(title: text.autoPowerOff, items: items, cornerRadius: 15) {
            HStack(spacing: 6) {
                Image(systemName: "powersleep")
                    .font(Design.Typeface.glyph(10.5, weight: .semibold))
                    .foregroundStyle(Design.Ink.primary)
                    .frame(width: 22, height: 22)
                    .background(Design.Ink.fillRaised, in: Circle())
                Text(current.title(text, locale: locale, short: true))
                    .font(Design.Typeface.caption)
                    .foregroundStyle(Design.Ink.secondary)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Design.Ink.tertiary)
            }
            .padding(.leading, 4)
            .padding(.trailing, 10)
            .frame(height: 30)
            .background(Design.Ink.fill, in: Capsule(style: .continuous))
            .help(text.autoPowerOff)
        }
    }

    // MARK: Equalizer

    private var equalizerBody: some View {
        let preset = SonyEqualizerPreset(rawValue: headphones.eqPreset) ?? .manual
        let presetItems = SonyEqualizerPreset.allCases.map { option in
            NotchMenuItem(title: option.title(text), checked: option == preset) {
                headphones.setEqualizerPreset(option.rawValue)
            }
        }
        let labels = ["400", "1k", "2.5k", "6.3k", "16k"]
        let bands = Array(headphones.eqBands.prefix(labels.count))
        return VStack(spacing: Design.Space.s) {
            HStack {
                NotchMenuButton(title: text.equalizer, items: presetItems, cornerRadius: 9) {
                    NotchBandMenuLabel(title: preset.title(text), symbol: "slider.vertical.3")
                }
                Spacer()
                if headphones.equalizerWritable {
                    Button {
                        headphones.resetEqualizer()
                    } label: {
                        Label(text.reset, systemImage: "arrow.counterclockwise")
                            .font(Design.Typeface.caption)
                            .foregroundStyle(Design.Ink.secondary)
                            .padding(.horizontal, 10)
                            .frame(height: 24)
                            .background(Design.Ink.fill, in: Capsule(style: .continuous))
                    }
                    .buttonStyle(NotchButtonStyle(cornerRadius: 12))
                }
            }

            if headphones.equalizerWritable && !bands.isEmpty {
                HStack(spacing: Design.Space.m) {
                    if headphones.eqHasClearBass {
                        SonyClearBassFader(
                            label: text.clearBass,
                            value: headphones.clearBass,
                            onChange: { headphones.setClearBass($0, final: false) },
                            onCommit: { headphones.setClearBass($0, final: true) }
                        )
                        .frame(width: 44)
                        Rectangle().fill(Design.Ink.fill).frame(width: 1).padding(.vertical, 6)
                    }
                    SonyEQGraph(
                        values: bands,
                        labels: Array(labels.prefix(bands.count)),
                        tint: Design.Accent.violet,
                        onChange: { index, value in headphones.setEqualizerBand(index, value: value, final: false) },
                        onCommit: { index, value in headphones.setEqualizerBand(index, value: value, final: true) }
                    )
                }
                .padding(Design.Space.s + 2)
                .frame(maxHeight: .infinity)
                .notchCard(cornerRadius: Design.Radius.tile + 2)
            } else {
                VStack(spacing: Design.Space.s) {
                    Image(systemName: "lock.fill")
                        .font(Design.Typeface.glyph(14))
                        .foregroundStyle(Design.Ink.tertiary)
                    Text(text.equalizerReadOnly)
                        .font(Design.Typeface.callout)
                        .foregroundStyle(Design.Ink.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .notchCard(cornerRadius: Design.Radius.tile + 2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func toggleEqualizer() {
        withAnimation(Design.Motion.resolve(Design.Motion.snappy, reduceMotion: reduceMotion)) {
            showingEqualizer.toggle()
        }
    }

    private func closeEqualizer() {
        withAnimation(Design.Motion.resolve(Design.Motion.snappy, reduceMotion: reduceMotion)) {
            showingEqualizer = false
        }
    }
}

// MARK: - What the page draws

/// One reading of the headset, live or for the Settings preview, so the
/// page draws both the same way.
private struct SonyHeadphonesReading {
    var isPreview: Bool
    var mode: SonyAmbientMode
    var ambientLevel: Int
    var maxLevel: Int
    var focusOnVoice: Bool
    var supportsEqualizer: Bool
    var batteryLevel: Int
    var batteryCharging: Bool
    var hasDualBattery: Bool
    var batteryLeft: Int
    var batteryRight: Int
    var batteryCase: Int

    static let preview = SonyHeadphonesReading(
        isPreview: true, mode: .noiseCanceling, ambientLevel: 12, maxLevel: 20,
        focusOnVoice: false, supportsEqualizer: false, batteryLevel: 80, batteryCharging: false,
        hasDualBattery: false, batteryLeft: -1, batteryRight: -1, batteryCase: -1)

    static func live(_ service: SonyHeadphonesService) -> SonyHeadphonesReading {
        SonyHeadphonesReading(
            isPreview: false, mode: service.mode, ambientLevel: service.ambientLevel,
            maxLevel: service.maxAmbientLevel, focusOnVoice: service.focusOnVoice,
            supportsEqualizer: service.supportsEqualizer, batteryLevel: service.batteryLevel,
            batteryCharging: service.batteryCharging, hasDualBattery: service.hasDualBattery,
            batteryLeft: service.batteryLeft, batteryRight: service.batteryRight,
            batteryCase: service.batteryCase)
    }
}

extension SonyAmbientMode {
    /// The color a mode lights its tile with: violet for silence, mint for
    /// letting the room in, and a plain raised fill for off.
    var accent: Color {
        switch self {
        case .noiseCanceling: return NotchDesign.Accent.violet
        case .ambientSound: return NotchDesign.Accent.mint
        case .off: return Color.white.opacity(0.22)
        }
    }

    /// Text on the lit tile: mint is light enough to need dark ink.
    var accentInk: Color {
        self == .ambientSound ? Color.black.opacity(0.85) : .white
    }
}

/// The headset's battery as rings: one large ring for over-ear headphones,
/// left, right and case for earbuds.
private struct SonyBatteryCard: View {
    let reading: SonyHeadphonesReading
    let text: NotchHeadphonesStrings
    let locale: Locale

    var body: some View {
        Group {
            if reading.hasDualBattery {
                HStack(spacing: NotchDesign.Space.s) {
                    labelledRing(reading.batteryLeft, label: text.leftShort, charging: reading.batteryCharging)
                    labelledRing(reading.batteryRight, label: text.rightShort, charging: reading.batteryCharging)
                    if (0...100).contains(reading.batteryCase) {
                        labelledRing(reading.batteryCase, label: text.caseShort, charging: false)
                    }
                }
                .padding(.horizontal, NotchDesign.Space.s + 2)
            } else {
                VStack(spacing: 6) {
                    NotchBatteryRing(percent: reading.batteryLevel, charging: reading.batteryCharging,
                                     diameter: 48, lineWidth: 4.5, symbol: "headphones")
                    Text(percentText(reading.batteryLevel))
                        .font(NotchDesign.Typeface.numeric(13))
                        .foregroundStyle(NotchDesign.Ink.primary)
                        .contentTransition(.numericText())
                }
                .frame(width: 84)
            }
        }
        .frame(maxHeight: .infinity)
        .notchCard(cornerRadius: NotchDesign.Radius.tile + 3)
        .accessibilityElement(children: .combine)
    }

    private func labelledRing(_ percent: Int, label: String, charging: Bool) -> some View {
        VStack(spacing: 5) {
            NotchBatteryRing(percent: percent, charging: charging, diameter: 32, lineWidth: 3.5, symbol: nil)
            Text(label)
                .font(NotchDesign.Typeface.micro)
                .foregroundStyle(NotchDesign.Ink.secondary)
        }
    }

    private func percentText(_ value: Int) -> String {
        guard (0...100).contains(value) else { return "–" }
        return (Double(value) / 100).formatted(.percent.precision(.fractionLength(0)).locale(locale))
    }
}

/// Noise control as three tiles. The lit tile slides between them and takes
/// the chosen mode's color, so the page says which mode is on from across
/// the room.
private struct SonyNoiseControl: View {
    let selection: SonyAmbientMode
    let text: NotchHeadphonesStrings
    let select: (SonyAmbientMode) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var lit

    private let options: [SonyAmbientMode] = [.noiseCanceling, .off, .ambientSound]

    var body: some View {
        HStack(spacing: 4) {
            ForEach(options) { option in
                tile(option, selected: selection == option)
            }
        }
        .padding(4)
        .notchCard(cornerRadius: NotchDesign.Radius.tile + 4)
        .animation(NotchDesign.Motion.resolve(NotchDesign.Motion.bouncy, reduceMotion: reduceMotion),
                   value: selection)
    }

    private func tile(_ option: SonyAmbientMode, selected: Bool) -> some View {
        Button { select(option) } label: {
            VStack(spacing: 4) {
                Image(systemName: option.symbol)
                    .font(NotchDesign.Typeface.glyph(15, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                Text(option.shortTitle(text))
                    .font(NotchDesign.Typeface.caption)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(selected ? option.accentInk : NotchDesign.Ink.secondary)
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: NotchDesign.Radius.tile, style: .continuous)
                        .fill(option.accent.gradient)
                        .shadow(color: option == .off ? .clear : option.accent.opacity(0.45), radius: 8, y: 2)
                        .matchedGeometryEffect(id: "lit", in: lit)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: NotchDesign.Radius.tile, style: .continuous))
        }
        .buttonStyle(NotchButtonStyle(cornerRadius: NotchDesign.Radius.tile, highlights: !selected))
        .accessibilityLabel(option.title(text))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(option.title(text))
    }
}

/// A round toggle, as Control Center draws its own.
private struct SonyRoundToggle: View {
    let symbol: String
    let title: String
    let active: Bool
    let tint: Color
    var diameter: CGFloat = 28
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(NotchDesign.Typeface.glyph(diameter * 0.42, weight: .semibold))
                .foregroundStyle(active ? Color.black.opacity(0.85) : NotchDesign.Ink.secondary)
                .frame(width: diameter, height: diameter)
                .background(active ? AnyShapeStyle(tint.gradient) : AnyShapeStyle(NotchDesign.Ink.fillRaised),
                            in: Circle())
                .contentShape(Circle())
                .animation(NotchDesign.Motion.resolve(NotchDesign.Motion.snappy, reduceMotion: reduceMotion),
                           value: active)
        }
        .buttonStyle(NotchButtonStyle(cornerRadius: diameter / 2))
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// A headset feature as a pill: its glyph in a circle that lights when on.
private struct SonyFeaturePill: View {
    let symbol: String
    let title: String
    let active: Bool
    let tint: Color
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(NotchDesign.Typeface.glyph(10.5, weight: .semibold))
                    .foregroundStyle(active ? Color.black.opacity(0.85) : NotchDesign.Ink.primary)
                    .frame(width: 22, height: 22)
                    .background(active ? AnyShapeStyle(tint.gradient) : AnyShapeStyle(NotchDesign.Ink.fillRaised),
                                in: Circle())
                Text(title)
                    .font(NotchDesign.Typeface.caption)
                    .foregroundStyle(active ? NotchDesign.Ink.primary : NotchDesign.Ink.secondary)
                    .lineLimit(1)
            }
            .padding(.leading, 4)
            .padding(.trailing, 11)
            .frame(height: 30)
            .background(NotchDesign.Ink.fill, in: Capsule(style: .continuous))
            .contentShape(Capsule(style: .continuous))
            .animation(NotchDesign.Motion.resolve(NotchDesign.Motion.snappy, reduceMotion: reduceMotion),
                       value: active)
        }
        .buttonStyle(NotchButtonStyle(cornerRadius: 15))
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// The status when no headset is talking to the page: the headset's glyph,
/// a ring that turns while it connects, and one clear button.
private struct SonyHeadphonesStatusView: View {
    let name: String
    let message: String
    let connecting: Bool
    let connectTitle: String
    let connect: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var spin = false

    var body: some View {
        HStack(spacing: NotchDesign.Space.l) {
            ZStack {
                Circle().fill(NotchDesign.Ink.fill)
                Image(systemName: "headphones")
                    .font(NotchDesign.Typeface.glyph(24, weight: .regular))
                    .foregroundStyle(NotchDesign.Ink.secondary)
                if connecting {
                    if reduceMotion {
                        Circle().stroke(NotchDesign.Accent.violet.opacity(0.7), lineWidth: 2.5)
                    } else {
                        Circle()
                            .trim(from: 0, to: 0.28)
                            .stroke(NotchDesign.Accent.violet, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                            .rotationEffect(.degrees(spin ? 360 : 0))
                            .animation(.linear(duration: 0.9).repeatForever(autoreverses: false), value: spin)
                            .onAppear { spin = true }
                            .onDisappear { spin = false }
                    }
                }
            }
            .frame(width: 60, height: 60)

            VStack(alignment: .leading, spacing: NotchDesign.Space.xs) {
                if !name.isEmpty {
                    Text(name)
                        .font(NotchDesign.Typeface.headline)
                        .foregroundStyle(NotchDesign.Ink.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text(message)
                    .font(NotchDesign.Typeface.callout)
                    .foregroundStyle(NotchDesign.Ink.secondary)
                    .lineLimit(2)
                if !connecting {
                    Button(action: connect) {
                        Text(connectTitle)
                            .font(NotchDesign.Typeface.body.weight(.semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 14)
                            .frame(height: 26)
                            .background(Color.white, in: Capsule(style: .continuous))
                    }
                    .buttonStyle(NotchButtonStyle(cornerRadius: 13, highlights: false))
                    .padding(.top, NotchDesign.Space.xs)
                }
            }
            .frame(maxWidth: 240, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(NotchDesign.Motion.resolve(NotchDesign.Motion.smooth, reduceMotion: reduceMotion), value: connecting)
    }
}

/// Five bands as one curve, the way a studio equalizer draws them: drag
/// anywhere in a band's column to set it, and the curve and its glow follow.
private struct SonyEQGraph: View {
    let values: [Int]
    let labels: [String]
    let tint: Color
    let onChange: (Int, Int) -> Void
    let onCommit: (Int, Int) -> Void
    @State private var dragging: Int?
    @State private var dragValue: Int?

    private static let range: ClosedRange<Int> = -10...10

    var body: some View {
        VStack(spacing: 6) {
            GeometryReader { proxy in
                graph(in: proxy.size)
            }
            HStack(spacing: 0) {
                ForEach(labels.indices, id: \.self) { index in
                    Text(labels[index])
                        .font(NotchDesign.Typeface.micro)
                        .foregroundStyle(dragging == index ? NotchDesign.Ink.primary : NotchDesign.Ink.tertiary)
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(labels.indices.map { "\(labels[$0]) \(Self.signed(values[$0]))" }.joined(separator: ", "))
    }

    private func graph(in size: CGSize) -> some View {
        let points = positions(in: size)
        return ZStack {
            // Zero, and the top and bottom of the range.
            Path { path in
                for fraction in [0.0, 0.5, 1.0] {
                    let y = size.height * fraction
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: size.width, y: y))
                }
            }
            .stroke(NotchDesign.Ink.fillRaised, style: StrokeStyle(lineWidth: 1, dash: [2, 3]))

            // The glow under the curve, down to zero.
            Self.curve(through: points, closingAt: size.height / 2)
                .fill(LinearGradient(colors: [tint.opacity(0.38), tint.opacity(0.04)],
                                     startPoint: .top, endPoint: .bottom))
            Self.curve(through: points, closingAt: nil)
                .stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))

            ForEach(points.indices, id: \.self) { index in
                knob(at: points[index], index: index)
            }
        }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    let index = dragging ?? column(at: drag.startLocation.x, width: size.width)
                    dragging = index
                    let value = level(at: drag.location.y, height: size.height)
                    if value != dragValue {
                        dragValue = value
                        onChange(index, value)
                    }
                }
                .onEnded { drag in
                    let index = dragging ?? column(at: drag.startLocation.x, width: size.width)
                    onCommit(index, level(at: drag.location.y, height: size.height))
                    dragging = nil
                    dragValue = nil
                }
        )
        .animation(.spring(duration: 0.22, bounce: 0.1), value: values)
    }

    @ViewBuilder
    private func knob(at point: CGPoint, index: Int) -> some View {
        let active = dragging == index
        Circle()
            .fill(Color.white)
            .frame(width: active ? 13 : 9, height: active ? 13 : 9)
            .shadow(color: tint.opacity(0.6), radius: active ? 6 : 3)
            .position(point)
        if active {
            Text(Self.signed(currentValue(index)))
                .font(NotchDesign.Typeface.numeric(10))
                .foregroundStyle(NotchDesign.Ink.primary)
                .padding(.horizontal, 5)
                .frame(height: 16)
                .background(Color.black.opacity(0.6), in: Capsule(style: .continuous))
                .position(x: point.x, y: max(8, point.y - 16))
        }
    }

    private func currentValue(_ index: Int) -> Int {
        dragging == index ? (dragValue ?? values[index]) : values[index]
    }

    static func signed(_ value: Int) -> String { value > 0 ? "+\(value)" : "\(value)" }

    private func positions(in size: CGSize) -> [CGPoint] {
        guard !values.isEmpty else { return [] }
        let step = size.width / CGFloat(values.count)
        let span = CGFloat(Self.range.upperBound - Self.range.lowerBound)
        return values.indices.map { index in
            let fraction = CGFloat(currentValue(index) - Self.range.lowerBound) / span
            return CGPoint(x: step * (CGFloat(index) + 0.5), y: size.height * (1 - fraction))
        }
    }

    private func column(at x: CGFloat, width: CGFloat) -> Int {
        guard !values.isEmpty, width > 0 else { return 0 }
        return min(values.count - 1, max(0, Int(x / (width / CGFloat(values.count)))))
    }

    private func level(at y: CGFloat, height: CGFloat) -> Int {
        guard height > 0 else { return 0 }
        let fraction = 1 - min(1, max(0, y / height))
        let span = CGFloat(Self.range.upperBound - Self.range.lowerBound)
        return Int((fraction * span).rounded()) + Self.range.lowerBound
    }

    /// A smooth curve through the points (Catmull-Rom as cubic Béziers),
    /// optionally closed down to a baseline for the fill beneath it.
    static func curve(through points: [CGPoint], closingAt baseline: CGFloat?) -> Path {
        var path = Path()
        guard let first = points.first, let last = points.last else { return path }
        if let baseline {
            path.move(to: CGPoint(x: first.x, y: baseline))
            path.addLine(to: first)
        } else {
            path.move(to: first)
        }
        for index in 0..<(points.count - 1) {
            let p0 = points[max(0, index - 1)]
            let p1 = points[index]
            let p2 = points[index + 1]
            let p3 = points[min(points.count - 1, index + 2)]
            let c1 = CGPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6)
            let c2 = CGPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6)
            path.addCurve(to: p2, control1: c1, control2: c2)
        }
        if let baseline {
            path.addLine(to: CGPoint(x: last.x, y: baseline))
            path.closeSubpath()
        }
        return path
    }
}

/// Clear Bass as a single fader in its own orange, apart from the curve.
private struct SonyClearBassFader: View {
    let label: String
    let value: Int
    let onChange: (Int) -> Void
    let onCommit: (Int) -> Void

    var body: some View {
        VStack(spacing: 6) {
            Text(value > 0 ? "+\(value)" : "\(value)")
                .font(NotchDesign.Typeface.numeric(10))
                .foregroundStyle(NotchDesign.Ink.secondary)
            GeometryReader { proxy in
                fader(height: max(24, proxy.size.height))
            }
            Text(label)
                .font(NotchDesign.Typeface.micro)
                .foregroundStyle(NotchDesign.Ink.tertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value > 0 ? "+\(value)" : "\(value)")
    }

    private func fader(height: CGFloat) -> some View {
        let fraction = CGFloat(value + 10) / 20
        return ZStack(alignment: .bottom) {
            Capsule(style: .continuous).fill(NotchDesign.Ink.fill)
            Capsule(style: .continuous)
                .fill(NotchDesign.Accent.orange.gradient)
                .frame(height: max(10, height * fraction))
        }
        .frame(width: 12)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { drag in onChange(Self.level(drag.location.y, height: height)) }
                .onEnded { drag in onCommit(Self.level(drag.location.y, height: height)) }
        )
        .animation(.spring(duration: 0.22, bounce: 0.1), value: value)
    }

    private static func level(_ y: CGFloat, height: CGFloat) -> Int {
        let fraction = 1 - min(1, max(0, y / height))
        return Int((fraction * 20 - 10).rounded())
    }
}

private extension View {
    /// Soft edges on a row that scrolls sideways, so a cut-off pill fades
    /// rather than stops at a hard line.
    func sonyEdgeFade() -> some View {
        mask {
            LinearGradient(stops: [
                .init(color: .clear, location: 0),
                .init(color: .black, location: 0.03),
                .init(color: .black, location: 0.94),
                .init(color: .clear, location: 1),
            ], startPoint: .leading, endPoint: .trailing)
        }
    }
}
