// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import SwiftUI

struct NotchHeadphonesView: View {
    let size: CGSize
    @ObservedObject private var headphones = SonyHeadphonesService.shared
    @ObservedObject private var l10n = L10n.shared
    @State private var showingEqualizer = false
    @Environment(\.notchSettingsPreview) private var preview
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var text: NotchHeadphonesStrings { FeatureStrings.notchHeadphones(l10n.language) }
    private var locale: Locale { l10n.language.formattingLocale() }

    var body: some View {
        Group {
            if preview {
                connectedBody(
                    mode: .noiseCanceling,
                    ambientLevel: 12,
                    maxLevel: 20,
                    focusOnVoice: false,
                    supportsEqualizer: false,
                    isPreview: true
                )
            } else if headphones.connectionState == .connected {
                connectedBody(
                    mode: headphones.mode,
                    ambientLevel: headphones.ambientLevel,
                    maxLevel: headphones.maxAmbientLevel,
                    focusOnVoice: headphones.focusOnVoice,
                    supportsEqualizer: headphones.supportsEqualizer,
                    isPreview: false
                )
                .notchBand(leading: { bandLeading }, trailing: { bandTrailing })
            } else if headphones.connectionState == .connecting {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(text.connecting)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                NotchEmptyView(symbol: "headphones", message: disconnectedMessage) {
                    Button {
                        NotchService.shared.perform { SonyHeadphonesService.shared.connect() }
                    } label: {
                        Text(text.connect)
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(.white.opacity(0.14), in: Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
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

    private var disconnectedMessage: String {
        if let error = headphones.errorMessage, !error.isEmpty { return error }
        if !headphones.deviceName.isEmpty { return "\(headphones.deviceName) · \(text.notConnected)" }
        return text.notConnected
    }

    private var bandLeading: some View {
        let battery = headphones.currentSnapshot.formattedBattery(text, locale: locale)
        return HStack(spacing: 6) {
            Image(systemName: "headphones")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.cyan)
            Text(headphones.deviceName.isEmpty ? text.title : headphones.deviceName)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.middle)
            if !headphones.codec.isEmpty {
                Text(headphones.codec)
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.cyan.opacity(0.95))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(.cyan.opacity(0.16), in: Capsule(style: .continuous))
            }
            if let battery {
                HStack(spacing: 3) {
                    if headphones.batteryCharging {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.green)
                    }
                    Text(battery)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
        }
        .help(([headphones.deviceName, battery ?? "", headphones.firmware] as [String]).filter { !$0.isEmpty }.joined(separator: " · "))
    }

    private var bandTrailing: some View {
        HStack(spacing: 4) {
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

    @ViewBuilder
    private func connectedBody(mode: SonyAmbientMode, ambientLevel: Int, maxLevel: Int,
                               focusOnVoice: Bool, supportsEqualizer: Bool, isPreview: Bool) -> some View {
        if showingEqualizer && supportsEqualizer && !isPreview {
            equalizerBody
        } else {
            VStack(alignment: .leading, spacing: 10) {
                SonyModePicker(selection: mode, text: text) { selected in
                    if !isPreview { headphones.setMode(selected) }
                }

                let ambientActive = mode == .ambientSound
                HStack(spacing: 8) {
                    Text(text.level)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Slider(
                        value: Binding(
                            get: { Double(ambientLevel) },
                            set: { value in if !isPreview { headphones.setLevel(Int(value.rounded()), final: false) } }
                        ),
                        in: 1...Double(max(maxLevel, 2)),
                        step: 1,
                        onEditingChanged: { editing in
                            if !isPreview, !editing { headphones.setLevel(headphones.ambientLevel, final: true) }
                        }
                    )
                    .controlSize(.small)
                    Text("\(ambientLevel)")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 22, alignment: .trailing)

                    Button {
                        if !isPreview { headphones.setFocusOnVoice(!focusOnVoice) }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "waveform.and.person.filled")
                                .font(.system(size: 10))
                            Text(text.focusOnVoiceShort)
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .foregroundStyle(focusOnVoice ? .black : .white.opacity(0.85))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(focusOnVoice ? Color.cyan : Color.white.opacity(0.12),
                                    in: Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(text.focusOnVoice)
                }
                .disabled(!ambientActive || isPreview)
                .opacity(ambientActive ? 1 : 0.42)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: ambientActive)

                if !isPreview && hasSecondaryControls {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            if headphones.hasSpeakToChat {
                                featureChip(
                                    symbol: headphones.speakToChat ? "person.wave.2.fill" : "person.wave.2",
                                    title: text.speakToChat,
                                    active: headphones.speakToChat
                                ) { headphones.setSpeakToChat(!headphones.speakToChat) }
                            }
                            if headphones.hasDsee {
                                featureChip(
                                    symbol: "waveform.badge.plus",
                                    title: text.dsee,
                                    active: headphones.dsee
                                ) { headphones.setDsee(!headphones.dsee) }
                            }
                            if headphones.hasAdaptiveVolume {
                                featureChip(
                                    symbol: "speaker.wave.2.bubble.fill",
                                    title: text.adaptiveVolume,
                                    active: headphones.adaptiveVolume
                                ) { headphones.setAdaptiveVolume(!headphones.adaptiveVolume) }
                            }
                            if headphones.hasAutoPowerOff {
                                autoPowerOffMenu
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
    }

    private var hasSecondaryControls: Bool {
        headphones.hasSpeakToChat || headphones.hasDsee || headphones.hasAdaptiveVolume || headphones.hasAutoPowerOff
    }

    private func featureChip(symbol: String, title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 10))
                Text(title).font(.system(size: 10.5, weight: .medium)).lineLimit(1)
            }
            .foregroundStyle(active ? .black : .white.opacity(0.85))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(active ? Color.cyan : Color.white.opacity(0.11), in: Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var autoPowerOffMenu: some View {
        let current = SonyAutoPowerOff(rawValue: headphones.autoPowerOff) ?? .off
        let items = SonyAutoPowerOff.allCases.map { option in
            NotchMenuItem(title: option.title(text, locale: locale), checked: option == current) {
                headphones.setAutoPowerOff(option.rawValue)
            }
        }
        return NotchMenuButton(title: text.autoPowerOff, items: items, cornerRadius: 10) {
            HStack(spacing: 4) {
                Image(systemName: "timer").font(.system(size: 10))
                Text("\(text.autoPowerOff): \(current.title(text, locale: locale, short: true))")
                    .font(.system(size: 10.5, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .semibold)).foregroundStyle(.secondary)
            }
            .foregroundStyle(.white.opacity(0.85))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.white.opacity(0.11), in: Capsule(style: .continuous))
        }
    }

    private var equalizerBody: some View {
        let preset = SonyEqualizerPreset(rawValue: headphones.eqPreset) ?? .manual
        let presetItems = SonyEqualizerPreset.allCases.map { option in
            NotchMenuItem(title: option.title(text), checked: option == preset) {
                headphones.setEqualizerPreset(option.rawValue)
            }
        }
        let labels = ["400", "1k", "2.5k", "6.3k", "16k"]
        return VStack(spacing: 8) {
            HStack {
                NotchMenuButton(title: text.equalizer, items: presetItems, cornerRadius: 8) {
                    NotchBandMenuLabel(title: "\(text.equalizer): \(preset.title(text))", symbol: "slider.vertical.3")
                }
                Spacer()
                if headphones.equalizerWritable {
                    Button {
                        headphones.resetEqualizer()
                    } label: {
                        Text(text.reset)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.white.opacity(0.10), in: Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }

            if headphones.equalizerWritable && !headphones.eqBands.isEmpty {
                HStack(spacing: 10) {
                    if headphones.eqHasClearBass {
                        SonyEQBandSlider(
                            label: text.clearBass,
                            value: headphones.clearBass,
                            accent: .orange,
                            onChange: { headphones.setClearBass($0, final: false) },
                            onCommit: { headphones.setClearBass($0, final: true) }
                        )
                    }
                    ForEach(Array(headphones.eqBands.prefix(labels.count).enumerated()), id: \.offset) { index, val in
                        SonyEQBandSlider(
                            label: labels[index],
                            value: val,
                            accent: .cyan,
                            onChange: { headphones.setEqualizerBand(index, value: $0, final: false) },
                            onCommit: { headphones.setEqualizerBand(index, value: $0, final: true) }
                        )
                    }
                }
                .frame(maxHeight: .infinity)
            } else {
                Text(text.equalizerReadOnly)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func toggleEqualizer() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
            showingEqualizer.toggle()
        }
    }

    private func closeEqualizer() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
            showingEqualizer = false
        }
    }
}

private struct SonyModePicker: View {
    let selection: SonyAmbientMode
    let text: NotchHeadphonesStrings
    let select: (SonyAmbientMode) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var pill

    private var options: [SonyAmbientMode] { [.noiseCanceling, .ambientSound, .off] }

    var body: some View {
        HStack(spacing: 3) {
            ForEach(options) { option in
                let selected = selection == option
                Button { select(option) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: option.symbol)
                            .font(.system(size: 10.5))
                        Text(option.title(text))
                            .font(.system(size: 11, weight: selected ? .semibold : .regular))
                            .lineLimit(1)
                    }
                    .foregroundStyle(selected ? .white : .secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(.white.opacity(0.22))
                                .matchedGeometryEffect(id: "sony-mode-pill", in: pill)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82), value: selection)
    }
}

private struct SonyEQBandSlider: View {
    let label: String
    let value: Int
    let accent: Color
    let onChange: (Int) -> Void
    let onCommit: (Int) -> Void

    var body: some View {
        VStack(spacing: 4) {
            Text(value > 0 ? "+\(value)" : "\(value)")
                .font(.system(size: 9.5, weight: .medium, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            GeometryReader { proxy in
                let height = max(24, proxy.size.height)
                let fraction = CGFloat(value + 10) / 20.0
                let fillHeight = max(4, height * fraction)
                ZStack(alignment: .bottom) {
                    Capsule(style: .continuous)
                        .fill(.white.opacity(0.12))
                    Capsule(style: .continuous)
                        .fill(accent.opacity(0.85))
                        .frame(height: fillHeight)
                }
                .frame(width: 10)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { drag in
                            let clamped = 1.0 - min(1.0, max(0.0, drag.location.y / height))
                            onChange(Int((clamped * 20.0 - 10.0).rounded()))
                        }
                        .onEnded { drag in
                            let clamped = 1.0 - min(1.0, max(0.0, drag.location.y / height))
                            onCommit(Int((clamped * 20.0 - 10.0).rounded()))
                        }
                )
            }
            Text(label)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }
}
