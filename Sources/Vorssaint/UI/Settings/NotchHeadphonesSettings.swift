// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import SwiftUI

/// Sony headphones preferences shown under Dynamic Island -> Headphones.
struct NotchHeadphonesSettingsControls: View {
    @ObservedObject private var headphones = SonyHeadphonesService.shared
    @ObservedObject private var l10n = L10n.shared
    @AppStorage(DefaultsKey.notchHeadphonesEnabled) private var enabled = false
    @AppStorage(DefaultsKey.sonyHeadphonesAutoConnect) private var autoConnect = true
    @AppStorage(DefaultsKey.sonyHeadphonesAutoReconnect) private var autoReconnect = true
    @AppStorage(DefaultsKey.notchHeadphonesModeAlerts) private var modeAlerts = true
    @AppStorage(DefaultsKey.notchHeadphonesConnectionAlerts) private var connectionAlerts = true
    @AppStorage(DefaultsKey.notchHeadphonesLowBatteryAlerts) private var lowBatteryAlerts = true
    @AppStorage(DefaultsKey.notchHeadphonesFeatureAlerts) private var featureAlerts = true

    private var text: NotchHeadphonesStrings { FeatureStrings.notchHeadphones(l10n.language) }
    private var locale: Locale { l10n.language.formattingLocale() }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(text.title, isOn: $enabled)
                .disabled(!AppFeature.notchAccessories.isAvailable)
            Text(text.summary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if enabled {
                HStack(spacing: 8) {
                    Circle()
                        .fill(headphones.connected ? Color.green : Color.secondary.opacity(0.5))
                        .frame(width: 7, height: 7)
                    if headphones.connected {
                        let battery = headphones.currentSnapshot.formattedBattery(text, locale: locale)
                        Text([headphones.deviceName, battery].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption.weight(.medium))
                    } else if headphones.connectionState == .connecting {
                        Text(text.connecting)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(headphones.deviceName.isEmpty ? text.notConnected : "\(headphones.deviceName) · \(text.notConnected)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if headphones.connected {
                        Button(text.disconnect) { headphones.disconnect() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    } else if headphones.connectionState == .disconnected {
                        Button(text.connect) { headphones.connect() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
                .padding(.vertical, 2)

                Divider()
                Toggle(text.autoConnect, isOn: $autoConnect)
                Toggle(text.autoReconnect, isOn: $autoReconnect)

                Divider()
                Text(text.notificationsTitle)
                    .font(.subheadline.weight(.medium))
                Toggle(text.modeAlerts, isOn: $modeAlerts)
                Toggle(text.connectionAlerts, isOn: $connectionAlerts)
                Toggle(text.lowBatteryAlerts, isOn: $lowBatteryAlerts)
                Toggle(text.featureAlerts, isOn: $featureAlerts)
            }
        }
        .onChange(of: enabled) { NotchService.shared.syncWithPreferences() }
    }
}
