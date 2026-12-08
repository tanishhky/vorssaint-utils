// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation

enum NotchHeadphonesTests {
    static func run(_ suite: TestSuite) {
        transitionDetector(suite)
        moduleAndEventSupport(suite)
    }

    private static func transitionDetector(_ suite: TestSuite) {
        let strings = FeatureStrings.notchHeadphones(.enUS)
        let locale = Locale(identifier: "en_US")
        var detector = SonyHeadphonesTransitionDetector()

        // Disconnected at rest emits nothing.
        let idle = SonyHeadphonesSnapshot(connected: false, deviceKey: "mac1", deviceName: "WH-1000XM5")
        suite.expect(detector.process(idle, batterySummary: nil).isEmpty,
                     "idle disconnected snapshots emit no alerts")

        // Initial connect emits only .connected (with battery), suppressing initial mode/capability noise.
        var s = SonyHeadphonesSnapshot(
            connected: true,
            deviceKey: "mac1",
            deviceName: "WH-1000XM5",
            mode: .noiseCanceling,
            ambientLevel: 10,
            focusOnVoice: false,
            batteryLevel: 85,
            batteryCharging: false,
            hasDualBattery: false,
            supportsEqualizer: true,
            eqPreset: SonyEqualizerPreset.off.rawValue,
            hasDsee: false,
            dsee: false,
            hasSpeakToChat: false,
            speakToChat: false,
            hasAdaptiveVolume: false,
            adaptiveVolume: false
        )
        let connectAlerts = detector.process(s, batterySummary: s.formattedBattery(strings, locale: locale))
        suite.expect(connectAlerts == [.connected(device: "WH-1000XM5", batterySummary: "85%")],
                     "first connected reading emits connected alert with formatted battery only")

        // Second handshake callback reveals optional capabilities: must adopt silently without fake toggles.
        s.hasSpeakToChat = true
        s.speakToChat = true
        s.hasDsee = true
        s.dsee = true
        s.hasAdaptiveVolume = true
        s.adaptiveVolume = false
        suite.expect(detector.process(s, batterySummary: s.formattedBattery(strings, locale: locale)).isEmpty,
                     "delayed capability discovery adopts initial feature states silently")

        // Mode change (physical button or UI): Noise Canceling -> Ambient Sound.
        s.mode = .ambientSound
        s.ambientLevel = 14
        let modeAlerts = detector.process(s, batterySummary: s.formattedBattery(strings, locale: locale))
        suite.expect(modeAlerts == [.modeChanged(device: "WH-1000XM5", mode: .ambientSound, level: 14, focusOnVoice: false)],
                     "ambient mode change emits modeChanged alert with level")

        // Focus on Voice toggle while mode stays Ambient Sound.
        s.focusOnVoice = true
        suite.expect(detector.process(s, batterySummary: nil) == [.featureToggled(feature: .focusOnVoice, enabled: true)],
                     "focus on voice toggle emits featureToggled alert")

        // Speak-to-Chat toggle + EQ preset change + DSEE toggle.
        s.speakToChat = false
        s.eqPreset = SonyEqualizerPreset.bright.rawValue
        s.dsee = false
        let featureAlerts = detector.process(s, batterySummary: nil)
        suite.expect(featureAlerts.contains(.featureToggled(feature: .speakToChat, enabled: false))
                        && featureAlerts.contains(.featureToggled(feature: .dsee, enabled: false))
                        && featureAlerts.contains(.equalizerPresetChanged(preset: .bright)),
                     "Speak-to-Chat, DSEE and EQ preset transitions emit individual alerts")

        // Low battery edge trigger & hysteresis (<= 20% warns once, recovers at >= 25% or charging).
        s.batteryLevel = 20
        suite.expect(detector.process(s, batterySummary: "20%") == [.lowBattery(device: "WH-1000XM5", percent: 20)],
                     "dropping to 20% battery emits lowBattery alert")
        s.batteryLevel = 19
        suite.expect(detector.process(s, batterySummary: "19%").isEmpty,
                     "continued low battery at 19% does not repeat alert")
        s.batteryLevel = 25
        suite.expect(detector.process(s, batterySummary: "25%").isEmpty,
                     "recovering to 25% resets low-battery hysteresis silently")
        s.batteryLevel = 18
        suite.expect(detector.process(s, batterySummary: "18%") == [.lowBattery(device: "WH-1000XM5", percent: 18)],
                     "dropping back below 20% after recovery alerts again")
        s.batteryCharging = true
        s.batteryLevel = 18
        suite.expect(detector.process(s, batterySummary: "18% · Charging").isEmpty,
                     "charging resets hysteresis without spurious alert")

        // Dual battery formatting and minimum active bud check (case ignored for headset low battery warning).
        let earbuds = SonyHeadphonesSnapshot(
            connected: true,
            deviceKey: "buds1",
            deviceName: "WF-1000XM5",
            hasDualBattery: true,
            batteryLeft: 15,
            batteryRight: 70,
            batteryCase: 90
        )
        suite.expect(earbuds.formattedBattery(strings, locale: locale) == "L 15% · R 70% · Case 90%"
                        && earbuds.lowestActiveBattery == 15,
                     "dual battery formats Left/Right/Case and ignores Case for active bud minimum")
        var budsDetector = SonyHeadphonesTransitionDetector()
        let budAlerts = budsDetector.process(earbuds, batterySummary: earbuds.formattedBattery(strings, locale: locale))
        suite.expect(budAlerts == [
            .connected(device: "WF-1000XM5", batterySummary: "L 15% · R 70% · Case 90%"),
            .lowBattery(device: "WF-1000XM5", percent: 15)
        ], "connecting with a low bud emits both connected and lowBattery alerts")

        // Disconnect alert.
        s.connected = false
        suite.expect(detector.process(s, batterySummary: nil) == [.disconnected(device: "WH-1000XM5")],
                     "disconnect emits disconnected alert carrying the headset name")
        suite.expect(detector.process(s, batterySummary: nil).isEmpty,
                     "duplicate disconnect does not re-emit alert")
    }

    private static func moduleAndEventSupport(_ suite: TestSuite) {
        let domain = "com.vorssaint.tests.headphones.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.register(defaults: Defaults.registeredDefaults)

        suite.expect(NotchModule.headphones.shortcutKey == "h"
                        && Set(NotchModule.allCases.map(\.shortcutKey)).count == NotchModule.allCases.count,
                     "Headphones module claims unique shortcut key h")
        suite.expect(Defaults.registeredDefaults[DefaultsKey.notchHeadphonesEnabled] as? Bool == false
                        && !NotchHeadphonesSupport.isEnabled(in: defaults)
                        && !NotchSupport.routes(.headphones, in: defaults),
                     "Headphones stays opt-in by default until enabled")

        defaults.set(true, forKey: DefaultsKey.notchEnabled)
        defaults.set(true, forKey: AppFeature.notch.availabilityKey)
        defaults.set(true, forKey: AppFeature.notchAccessories.availabilityKey)
        defaults.set(true, forKey: DefaultsKey.notchHeadphonesEnabled)

        suite.expect(NotchSupport.modules(in: defaults).contains(.headphones)
                        && NotchHeadphonesSupport.isEnabled(in: defaults)
                        && NotchSupport.routes(.headphones, in: defaults),
                     "enabling Headphones surfaces the Dynamic Island page and event route")

        suite.expect(NotchHeadphonesSupport.looksLikeSonyHeadset("WH-1000XM5")
                        && NotchHeadphonesSupport.looksLikeSonyHeadset("LinkBuds S")
                        && !NotchHeadphonesSupport.looksLikeSonyHeadset("AirPods Pro"),
                     "Sony headset matcher distinguishes Sony headphones from unrelated Bluetooth devices")
    }
}
