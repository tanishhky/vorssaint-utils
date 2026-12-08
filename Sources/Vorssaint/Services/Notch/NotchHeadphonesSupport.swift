// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation

enum SonyHeadphonesConnectionState: Equatable {
    case disconnected, connecting, connected
}

enum SonyAmbientMode: Int, CaseIterable, Equatable, Identifiable {
    case off = 0
    case noiseCanceling = 1
    case ambientSound = 2

    var id: Int { rawValue }

    func title(_ strings: NotchHeadphonesStrings) -> String {
        switch self {
        case .noiseCanceling: return strings.noiseCanceling
        case .ambientSound: return strings.ambientSound
        case .off: return strings.off
        }
    }

    func shortTitle(_ strings: NotchHeadphonesStrings) -> String {
        switch self {
        case .noiseCanceling: return strings.noiseCancelingShort
        case .ambientSound: return strings.ambientShort
        case .off: return strings.off
        }
    }

    var symbol: String {
        switch self {
        case .noiseCanceling: return "waveform.circle.fill"
        case .ambientSound: return "ear"
        case .off: return "headphones"
        }
    }
}

enum SonyEqualizerPreset: Int, CaseIterable, Equatable, Identifiable {
    case off = 0x00
    case bright = 0x10
    case excited = 0x11
    case mellow = 0x12
    case relaxed = 0x13
    case vocal = 0x14
    case treble = 0x15
    case bass = 0x16
    case speech = 0x17
    case manual = 0xA0

    var id: Int { rawValue }

    func title(_ strings: NotchHeadphonesStrings) -> String {
        switch self {
        case .off: return strings.presetOff
        case .bright: return strings.presetBright
        case .excited: return strings.presetExcited
        case .mellow: return strings.presetMellow
        case .relaxed: return strings.presetRelaxed
        case .vocal: return strings.presetVocal
        case .treble: return strings.presetTreble
        case .bass: return strings.presetBass
        case .speech: return strings.presetSpeech
        case .manual: return strings.presetManual
        }
    }
}

enum SonyAutoPowerOff: Int, CaseIterable, Equatable, Identifiable {
    case off = 0
    case fiveMinutes = 1
    case thirtyMinutes = 2
    case oneHour = 3
    case threeHours = 4
    case whenTakenOff = 5

    var id: Int { rawValue }

    func title(_ strings: NotchHeadphonesStrings, locale: Locale, short: Bool = false) -> String {
        switch self {
        case .off: return strings.off
        case .fiveMinutes: return Measurement(value: 5, unit: UnitDuration.minutes)
            .formatted(.measurement(width: .abbreviated, usage: .asProvided).locale(locale))
        case .thirtyMinutes: return Measurement(value: 30, unit: UnitDuration.minutes)
            .formatted(.measurement(width: .abbreviated, usage: .asProvided).locale(locale))
        case .oneHour: return Measurement(value: 1, unit: UnitDuration.hours)
            .formatted(.measurement(width: .abbreviated, usage: .asProvided).locale(locale))
        case .threeHours: return Measurement(value: 3, unit: UnitDuration.hours)
            .formatted(.measurement(width: .abbreviated, usage: .asProvided).locale(locale))
        case .whenTakenOff: return strings.whenTakenOff
        }
    }
}

struct SonyHeadphonesSnapshot: Equatable {
    var connected = false
    var deviceKey = ""
    var deviceName = ""
    var mode: SonyAmbientMode = .off
    var ambientLevel = 10
    var focusOnVoice = false

    var batteryLevel = -1
    var batteryCharging = false
    var hasDualBattery = false
    var batteryLeft = -1
    var batteryRight = -1
    var batteryCase = -1

    var supportsEqualizer = false
    var eqPreset = 0
    var hasDsee = false
    var dsee = false
    var hasSpeakToChat = false
    var speakToChat = false
    var hasAdaptiveVolume = false
    var adaptiveVolume = false

    /// Lowest valid percentage across single or left/right batteries (case excluded for low-headset warning).
    var lowestActiveBattery: Int? {
        if hasDualBattery {
            let buds = [batteryLeft, batteryRight].filter { (0...100).contains($0) }
            if !buds.isEmpty { return buds.min() }
        }
        return (0...100).contains(batteryLevel) ? batteryLevel : nil
    }

    func formattedBattery(_ strings: NotchHeadphonesStrings, locale: Locale) -> String? {
        func percentText(_ value: Int) -> String {
            (Double(value) / 100).formatted(.percent.precision(.fractionLength(0)).locale(locale))
        }
        var parts: [String] = []
        if hasDualBattery {
            if (0...100).contains(batteryLeft) {
                parts.append("\(strings.leftShort) \(percentText(batteryLeft))")
            }
            if (0...100).contains(batteryRight) {
                parts.append("\(strings.rightShort) \(percentText(batteryRight))")
            }
            if (0...100).contains(batteryCase) {
                parts.append("\(strings.caseShort) \(percentText(batteryCase))")
            }
        } else if (0...100).contains(batteryLevel) {
            parts.append(percentText(batteryLevel))
        }
        guard !parts.isEmpty else { return nil }
        if batteryCharging { parts.append(strings.charging) }
        return parts.joined(separator: " · ")
    }
}

enum SonyHeadphonesAlert: Equatable {
    enum Feature: Equatable {
        case speakToChat, focusOnVoice, dsee, adaptiveVolume
    }

    case connected(device: String, batterySummary: String?)
    case disconnected(device: String)
    case modeChanged(device: String, mode: SonyAmbientMode, level: Int, focusOnVoice: Bool)
    case lowBattery(device: String, percent: Int)
    case featureToggled(feature: Feature, enabled: Bool)
    case equalizerPresetChanged(preset: SonyEqualizerPreset)
}

/// Emits Dynamic Island alerts only on real state changes after the initial
/// headset probe settles, suppressing handshake and delayed capability noise.
struct SonyHeadphonesTransitionDetector {
    private struct KnownCapabilities: Equatable {
        var equalizer = false
        var dsee = false
        var speakToChat = false
        var adaptiveVolume = false
    }

    private(set) var sessionActive = false
    private var previous = SonyHeadphonesSnapshot()
    private var capabilities = KnownCapabilities()
    private var warnedLowBatteryKeys: Set<String> = []

    mutating func process(_ next: SonyHeadphonesSnapshot, batterySummary: String?) -> [SonyHeadphonesAlert] {
        guard next.connected else {
            defer {
                sessionActive = false
                previous = next
                capabilities = KnownCapabilities()
            }
            guard sessionActive else { return [] }
            let name = previous.deviceName.isEmpty ? next.deviceName : previous.deviceName
            return [.disconnected(device: name)]
        }

        let key = next.deviceKey.isEmpty ? next.deviceName : next.deviceKey
        var alerts: [SonyHeadphonesAlert] = []

        if !sessionActive {
            sessionActive = true
            previous = next
            capabilities = KnownCapabilities(
                equalizer: next.supportsEqualizer,
                dsee: next.hasDsee,
                speakToChat: next.hasSpeakToChat,
                adaptiveVolume: next.hasAdaptiveVolume
            )
            alerts.append(.connected(device: next.deviceName, batterySummary: batterySummary))
            checkBattery(next, key: key, alerts: &alerts)
            return alerts
        }

        if next.mode != previous.mode {
            alerts.append(.modeChanged(device: next.deviceName, mode: next.mode,
                                       level: next.ambientLevel, focusOnVoice: next.focusOnVoice))
        } else if next.focusOnVoice != previous.focusOnVoice {
            alerts.append(.featureToggled(feature: .focusOnVoice, enabled: next.focusOnVoice))
        }

        if next.hasSpeakToChat {
            if capabilities.speakToChat, next.speakToChat != previous.speakToChat {
                alerts.append(.featureToggled(feature: .speakToChat, enabled: next.speakToChat))
            }
            capabilities.speakToChat = true
        }

        if next.hasDsee {
            if capabilities.dsee, next.dsee != previous.dsee {
                alerts.append(.featureToggled(feature: .dsee, enabled: next.dsee))
            }
            capabilities.dsee = true
        }

        if next.hasAdaptiveVolume {
            if capabilities.adaptiveVolume, next.adaptiveVolume != previous.adaptiveVolume {
                alerts.append(.featureToggled(feature: .adaptiveVolume, enabled: next.adaptiveVolume))
            }
            capabilities.adaptiveVolume = true
        }

        if next.supportsEqualizer {
            if capabilities.equalizer, next.eqPreset != previous.eqPreset {
                let preset = SonyEqualizerPreset(rawValue: next.eqPreset) ?? .manual
                alerts.append(.equalizerPresetChanged(preset: preset))
            }
            capabilities.equalizer = true
        }

        checkBattery(next, key: key, alerts: &alerts)
        previous = next
        return alerts
    }

    private mutating func checkBattery(_ snapshot: SonyHeadphonesSnapshot, key: String,
                                     alerts: inout [SonyHeadphonesAlert]) {
        guard !key.isEmpty else { return }
        guard let lowest = snapshot.lowestActiveBattery else { return }
        if snapshot.batteryCharging || lowest >= NotchHeadphonesSupport.recoveryThreshold {
            warnedLowBatteryKeys.remove(key)
            return
        }
        if lowest <= NotchHeadphonesSupport.lowBatteryThreshold, !warnedLowBatteryKeys.contains(key) {
            warnedLowBatteryKeys.insert(key)
            alerts.append(.lowBattery(device: snapshot.deviceName, percent: lowest))
        }
    }
}

enum NotchHeadphonesSupport {
    static let lowBatteryThreshold = 20
    static let recoveryThreshold = 25

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        NotchSupport.isEnabled(in: defaults)
            && AppFeature.notchAccessories.isAvailable(in: defaults)
            && defaults.bool(forKey: DefaultsKey.notchHeadphonesEnabled)
            && NotchSupport.modules(in: defaults).contains(.headphones)
    }

    static func looksLikeSonyHeadset(_ name: String) -> Bool {
        let prefixes = ["wh-", "wf-", "wi-", "mdr-", "srs-", "linkbuds", "ult wear", "inzone", "sony"]
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        return prefixes.contains { lower.hasPrefix($0) || lower.contains("sony") }
    }
}
