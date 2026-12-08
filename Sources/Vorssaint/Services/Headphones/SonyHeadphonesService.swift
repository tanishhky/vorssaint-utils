// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import Combine
import Foundation
import IOBluetooth
import SonyHeadphonesBridge

/// Watches classic/audio Bluetooth device connections so Sony headsets connect
/// automatically without opening a setup dialog once paired in macOS.
private final class SonyDeviceWatcher: NSObject {
    var onConnect: ((_ address: String, _ name: String) -> Void)?
    var onDisconnect: ((_ address: String) -> Void)?

    private var connectNotification: IOBluetoothUserNotification?
    private var disconnectNotifications: [String: IOBluetoothUserNotification] = [:]
    private var running = false

    func start() {
        guard !running else { return }
        running = true
        connectNotification = IOBluetoothDevice.register(
            forConnectNotifications: self,
            selector: #selector(deviceConnected(_:device:))
        )
        for case let device as IOBluetoothDevice in IOBluetoothDevice.pairedDevices() ?? [] where device.isConnected() {
            if let address = device.addressString { watchDisconnect(device, address: address) }
        }
    }

    func stop() {
        guard running else { return }
        running = false
        connectNotification?.unregister()
        connectNotification = nil
        disconnectNotifications.values.forEach { $0.unregister() }
        disconnectNotifications.removeAll()
    }

    @objc private func deviceConnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        guard running, let address = device.addressString else { return }
        watchDisconnect(device, address: address)
        onConnect?(address, device.name ?? "")
    }

    @objc private func deviceDisconnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        notification.unregister()
        guard let address = device.addressString else { return }
        disconnectNotifications[address] = nil
        guard running else { return }
        onDisconnect?(address)
    }

    private func watchDisconnect(_ device: IOBluetoothDevice, address: String) {
        guard disconnectNotifications[address] == nil else { return }
        disconnectNotifications[address] = device.register(
            forDisconnectNotification: self,
            selector: #selector(deviceDisconnected(_:device:))
        )
    }
}

private struct SonyPollGuard {
    private static let settleDuration: TimeInterval = 3.5
    private var userChangedAmbientUntil: TimeInterval = 0

    mutating func userChangedAmbient(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        userChangedAmbientUntil = now + Self.settleDuration
    }

    func shouldAcceptPoll(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        now >= userChangedAmbientUntil
    }
}

private struct SonyReconnectPolicy {
    private static let schedule: [TimeInterval] = [2, 4, 8, 15, 30]
    private var attempt = 0

    mutating func nextDelay() -> TimeInterval {
        let index = min(attempt, Self.schedule.count - 1)
        attempt += 1
        return Self.schedule[index]
    }

    mutating func reset() {
        attempt = 0
    }
}

private struct SonySendThrottle {
    private static let interval: TimeInterval = 0.08
    private var lastSent: TimeInterval = -.infinity

    mutating func shouldSend(final: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        if final || now - lastSent >= Self.interval {
            lastSent = now
            return true
        }
        return false
    }
}

/// Owns the Sony RFCOMM session (mode, EQ, DSEE, Speak-to-Chat, Adaptive
/// Volume, Auto Power-Off, single/dual battery) and pushes Dynamic Island
/// notices whenever state or battery thresholds change. Main thread only.
final class SonyHeadphonesService: ObservableObject {
    static let shared = SonyHeadphonesService()

    @Published private(set) var connectionState: SonyHeadphonesConnectionState = .disconnected
    var connected: Bool { connectionState == .connected }

    @Published private(set) var deviceName = ""
    @Published private(set) var deviceMac = ""
    @Published private(set) var protocolVersion = ""
    @Published private(set) var firmware = ""
    @Published private(set) var codec = ""
    @Published private(set) var maxAmbientLevel = 20

    @Published private(set) var mode: SonyAmbientMode = .off
    @Published private(set) var ambientLevel = 10
    @Published private(set) var focusOnVoice = false

    @Published private(set) var batteryLevel = -1
    @Published private(set) var batteryCharging = false
    @Published private(set) var hasDualBattery = false
    @Published private(set) var batteryLeft = -1
    @Published private(set) var batteryRight = -1
    @Published private(set) var batteryCase = -1

    @Published private(set) var supportsEqualizer = false
    @Published private(set) var equalizerWritable = false
    @Published private(set) var eqPreset = 0
    @Published private(set) var eqBands: [Int] = []
    @Published private(set) var eqHasClearBass = false
    @Published private(set) var clearBass = 0
    @Published private(set) var hasDsee = false
    @Published private(set) var dsee = false

    @Published private(set) var hasAutoPowerOff = false
    @Published private(set) var autoPowerOff = 0
    @Published private(set) var hasSpeakToChat = false
    @Published private(set) var speakToChat = false
    @Published private(set) var hasAdaptiveVolume = false
    @Published private(set) var adaptiveVolume = false

    @Published private(set) var errorMessage: String?

    private let bridge = HeadphonesBridge()
    private let watcher = SonyDeviceWatcher()
    private var pollGuard = SonyPollGuard()
    private var reconnectPolicy = SonyReconnectPolicy()
    private var levelThrottle = SonySendThrottle()
    private var eqThrottle = SonySendThrottle()
    private var transitionDetector = SonyHeadphonesTransitionDetector()

    private var timers: [Timer] = []
    private var reconnectTimer: Timer?
    private var reconnectAddress: String?
    private var pendingAutoConnectWork: DispatchWorkItem?
    private var userDisconnected = false
    private var awaitingInitialStatus = false
    private var active = false

    private init() {
        let savedName = UserDefaults.standard.string(forKey: DefaultsKey.sonyHeadphonesLastName) ?? ""
        let savedAddress = UserDefaults.standard.string(forKey: DefaultsKey.sonyHeadphonesLastAddress) ?? ""
        if !savedName.isEmpty { deviceName = savedName }
        if !savedAddress.isEmpty { deviceMac = savedAddress }
    }

    var currentSnapshot: SonyHeadphonesSnapshot {
        SonyHeadphonesSnapshot(
            connected: connected,
            deviceKey: deviceMac.isEmpty ? deviceName : deviceMac,
            deviceName: deviceName,
            mode: mode,
            ambientLevel: ambientLevel,
            focusOnVoice: focusOnVoice,
            batteryLevel: batteryLevel,
            batteryCharging: batteryCharging,
            hasDualBattery: hasDualBattery,
            batteryLeft: batteryLeft,
            batteryRight: batteryRight,
            batteryCase: batteryCase,
            supportsEqualizer: supportsEqualizer,
            eqPreset: eqPreset,
            hasDsee: hasDsee,
            dsee: dsee,
            hasSpeakToChat: hasSpeakToChat,
            speakToChat: speakToChat,
            hasAdaptiveVolume: hasAdaptiveVolume,
            adaptiveVolume: adaptiveVolume
        )
    }

    // MARK: - Lifecycle

    func syncWithPreferences() {
        guard NotchHeadphonesSupport.isEnabled() else { stop(); return }
        guard !active else { return }
        active = true
        watcher.onConnect = { [weak self] address, name in
            self?.headsetConnectedToMac(address: address, name: name)
        }
        watcher.onDisconnect = { [weak self] address in
            self?.headsetDisconnectedFromMac(address: address)
        }
        watcher.start()
        if autoConnectEnabled {
            autoConnectOnLaunch()
        }
    }

    func suspend() {
        guard active else { return }
        active = false
        pendingAutoConnectWork?.cancel(); pendingAutoConnectWork = nil
        watcher.stop()
        cancelReconnect()
        stopTimers()
        awaitingInitialStatus = false
        bridge.disconnect()
        connectionState = .disconnected
        // Clear session baseline quietly on system suspend/shutdown.
        _ = transitionDetector.process(currentSnapshot, batterySummary: nil)
    }

    func stop() {
        suspend()
    }

    // MARK: - Connection

    func connect() {
        userDisconnected = false
        pendingAutoConnectWork?.cancel(); pendingAutoConnectWork = nil
        cancelReconnect()
        connectionState = .connecting
        errorMessage = nil
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.bridge.scanAndConnect { [weak self] ok, error in
                self?.handleConnectResult(ok: ok, error: error, userInitiated: true)
            }
        }
    }

    func reconnect() {
        disconnect()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.active else { return }
            self.connect()
        }
    }

    func disconnect() {
        userDisconnected = true
        pendingAutoConnectWork?.cancel(); pendingAutoConnectWork = nil
        cancelReconnect()
        stopTimers()
        awaitingInitialStatus = false
        bridge.disconnect()
        connectionState = .disconnected
        emitAlertsIfNeeded()
    }

    private var autoConnectEnabled: Bool {
        UserDefaults.standard.object(forKey: DefaultsKey.sonyHeadphonesAutoConnect) as? Bool ?? true
    }

    private var autoReconnectEnabled: Bool {
        UserDefaults.standard.object(forKey: DefaultsKey.sonyHeadphonesAutoReconnect) as? Bool ?? true
    }

    private func handleConnectResult(ok: Bool, error: String?, userInitiated: Bool) {
        guard active else {
            bridge.disconnect()
            connectionState = .disconnected
            return
        }
        guard ok else {
            connectionState = .disconnected
            if userInitiated, let error { errorMessage = error }
            if !userInitiated, reconnectAddress != nil {
                if autoReconnectEnabled { scheduleReconnect() } else { cancelReconnect() }
            }
            return
        }
        cancelReconnect()
        connectionState = .connected
        errorMessage = nil
        awaitingInitialStatus = true
        syncFromBridge()
        if !deviceMac.isEmpty {
            UserDefaults.standard.set(deviceMac, forKey: DefaultsKey.sonyHeadphonesLastAddress)
        }
        if !deviceName.isEmpty {
            UserDefaults.standard.set(deviceName, forKey: DefaultsKey.sonyHeadphonesLastName)
        }
        bridge.refreshStatus { [weak self] in
            guard let self, self.connected else { return }
            self.syncFromBridge()
            self.awaitingInitialStatus = false
            self.emitAlertsIfNeeded()
        }
        startTimers()
    }

    private func linkLost() {
        stopTimers()
        awaitingInitialStatus = false
        bridge.disconnect()
        connectionState = .disconnected
        emitAlertsIfNeeded()
        guard active, autoReconnectEnabled, !userDisconnected, !deviceMac.isEmpty else { return }
        reconnectAddress = deviceMac
        scheduleReconnect()
    }

    private func autoConnect(toAddress address: String) {
        guard active, connectionState == .disconnected else { return }
        if autoReconnectEnabled { reconnectAddress = address }
        connectionState = .connecting
        bridge.connect(toAddress: address) { [weak self] ok, error in
            self?.handleConnectResult(ok: ok, error: error, userInitiated: false)
        }
    }

    private func autoConnectOnLaunch() {
        let rememberedRaw = UserDefaults.standard.string(forKey: DefaultsKey.sonyHeadphonesLastAddress) ?? ""
        let remembered = !rememberedRaw.isEmpty && HeadphonesBridge.isDeviceConnectedToMac(rememberedRaw) ? rememberedRaw : nil
        if let address = remembered ?? HeadphonesBridge.connectedSonyHeadsetAddress() ?? Self.connectedSonyAddressByName() {
            autoConnect(toAddress: address)
        }
    }

    private static func connectedSonyAddressByName() -> String? {
        for case let device as IOBluetoothDevice in IOBluetoothDevice.pairedDevices() ?? [] where device.isConnected() {
            if let name = device.name, NotchHeadphonesSupport.looksLikeSonyHeadset(name),
               let address = device.addressString, !address.isEmpty {
                return address
            }
        }
        return nil
    }

    private func headsetConnectedToMac(address: String, name: String) {
        guard active, autoConnectEnabled, connectionState == .disconnected else { return }
        let savedAddress = UserDefaults.standard.string(forKey: DefaultsKey.sonyHeadphonesLastAddress) ?? ""
        let matchesSony = NotchHeadphonesSupport.looksLikeSonyHeadset(name)
            || (!savedAddress.isEmpty && savedAddress.caseInsensitiveCompare(address) == .orderedSame)
        guard matchesSony else { return }
        userDisconnected = false
        cancelReconnect()
        pendingAutoConnectWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingAutoConnectWork = nil
            guard self.active, self.autoConnectEnabled, HeadphonesBridge.isDeviceConnectedToMac(address) else { return }
            self.autoConnect(toAddress: address)
        }
        pendingAutoConnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    private func headsetDisconnectedFromMac(address: String) {
        if address == reconnectAddress { cancelReconnect() }
        if !deviceMac.isEmpty, deviceMac.caseInsensitiveCompare(address) == .orderedSame, connected {
            stopTimers()
            awaitingInitialStatus = false
            bridge.disconnect()
            connectionState = .disconnected
            emitAlertsIfNeeded()
        }
    }

    private func cancelReconnect() {
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        reconnectAddress = nil
        reconnectPolicy.reset()
    }

    private func scheduleReconnect() {
        guard let address = reconnectAddress, active else { return }
        reconnectTimer?.invalidate()
        let timer = Timer(timeInterval: reconnectPolicy.nextDelay(), repeats: false) { [weak self] _ in
            guard let self, self.active else { return }
            guard self.autoReconnectEnabled, HeadphonesBridge.isDeviceConnectedToMac(address) else {
                self.cancelReconnect()
                return
            }
            self.autoConnect(toAddress: address)
        }
        RunLoop.main.add(timer, forMode: .common)
        reconnectTimer = timer
    }

    // MARK: - Actions

    func setMode(_ newMode: SonyAmbientMode) {
        mode = newMode
        pollGuard.userChangedAmbient()
        pushAmbient()
        emitAlertsIfNeeded()
    }

    func setLevel(_ level: Int, final: Bool) {
        ambientLevel = min(max(1, level), max(maxAmbientLevel, 2))
        pollGuard.userChangedAmbient()
        if mode == .ambientSound && levelThrottle.shouldSend(final: final) { pushAmbient() }
    }

    func setFocusOnVoice(_ on: Bool) {
        focusOnVoice = on
        pollGuard.userChangedAmbient()
        pushAmbient()
        emitAlertsIfNeeded()
    }

    func setEqualizerPreset(_ preset: Int) {
        eqPreset = preset
        bridge.setEqualizerPreset(preset) { [weak self] ok, error in self?.finish(ok, error) }
        emitAlertsIfNeeded()
    }

    func setEqualizerBand(_ index: Int, value: Int, final: Bool) {
        guard eqBands.indices.contains(index) else { return }
        eqBands[index] = min(10, max(-10, value))
        eqPreset = SonyEqualizerPreset.manual.rawValue
        if eqThrottle.shouldSend(final: final) { pushCustomEqualizer() }
        emitAlertsIfNeeded()
    }

    func setClearBass(_ value: Int, final: Bool) {
        clearBass = min(10, max(-10, value))
        eqPreset = SonyEqualizerPreset.manual.rawValue
        if eqThrottle.shouldSend(final: final) { pushCustomEqualizer() }
        emitAlertsIfNeeded()
    }

    func resetEqualizer() {
        eqBands = Array(repeating: 0, count: eqBands.count)
        clearBass = 0
        eqPreset = SonyEqualizerPreset.manual.rawValue
        pushCustomEqualizer()
        emitAlertsIfNeeded()
    }

    func setDsee(_ on: Bool) {
        dsee = on
        bridge.setDsee(on) { [weak self] ok, error in self?.finish(ok, error) }
        emitAlertsIfNeeded()
    }

    func setAutoPowerOff(_ index: Int) {
        autoPowerOff = index
        bridge.setAutoPowerOff(index) { [weak self] ok, error in self?.finish(ok, error) }
    }

    func setSpeakToChat(_ on: Bool) {
        speakToChat = on
        bridge.setSpeakToChat(on) { [weak self] ok, error in self?.finish(ok, error) }
        emitAlertsIfNeeded()
    }

    func setAdaptiveVolume(_ on: Bool) {
        adaptiveVolume = on
        bridge.setAdaptiveVolume(on) { [weak self] ok, error in self?.finish(ok, error) }
        emitAlertsIfNeeded()
    }

    private func pushAmbient() {
        let rawMode = SHCAmbientMode(rawValue: mode.rawValue) ?? .off
        bridge.applyMode(rawMode, level: ambientLevel, focusVoice: focusOnVoice) { [weak self] ok, error in
            self?.finish(ok, error)
        }
    }

    private func pushCustomEqualizer() {
        bridge.setCustomEqualizerBass(clearBass, bands: eqBands.map { NSNumber(value: $0) }) { [weak self] ok, error in
            self?.finish(ok, error)
        }
    }

    private func finish(_ ok: Bool, _ error: String?) {
        errorMessage = ok ? nil : error
    }

    // MARK: - Polling

    private func startTimers() {
        stopTimers()
        timers = [
            repeating(every: 1.5) { [weak self] in self?.checkLink() },
            repeating(every: 2.0) { [weak self] in self?.pollAmbient() },
            repeating(every: 60.0) { [weak self] in self?.pollBattery() },
        ]
    }

    private func stopTimers() {
        timers.forEach { $0.invalidate() }
        timers.removeAll()
    }

    private func repeating(every interval: TimeInterval, _ block: @escaping () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: true) { _ in block() }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    private func checkLink() {
        if connected && !bridge.connected { linkLost() }
    }

    private func pollAmbient() {
        guard connected, pollGuard.shouldAcceptPoll() else { return }
        bridge.refreshDynamic { [weak self] in
            guard let self, self.connected, self.pollGuard.shouldAcceptPoll() else { return }
            self.readAmbientFromBridge()
            self.emitAlertsIfNeeded()
        }
    }

    private func pollBattery() {
        guard connected else { return }
        bridge.refreshBattery { [weak self] in
            guard let self, self.connected else { return }
            self.readBatteryFromBridge()
            self.emitAlertsIfNeeded()
        }
    }

    // MARK: - Reading the bridge

    private func syncFromBridge() {
        let name = bridge.deviceName ?? ""
        if !name.isEmpty { deviceName = name }
        let mac = bridge.deviceMac ?? ""
        if !mac.isEmpty { deviceMac = mac }
        protocolVersion = bridge.protocolVersionString ?? ""
        maxAmbientLevel = max(2, bridge.maxAmbientLevel)
        if pollGuard.shouldAcceptPoll() { readAmbientFromBridge() }
        readBatteryFromBridge()
        supportsEqualizer = bridge.supportsEqualizer
        equalizerWritable = bridge.equalizerWritable
        eqPreset = bridge.eqPreset
        eqHasClearBass = bridge.equalizerHasClearBass
        clearBass = bridge.clearBass
        eqBands = (0..<bridge.equalizerBandCount).map { bridge.equalizerBand(at: $0) }
        hasDsee = bridge.hasDsee
        dsee = bridge.dsee
        hasAutoPowerOff = bridge.hasAutoPowerOff
        autoPowerOff = bridge.autoPowerOff
        hasSpeakToChat = bridge.hasSpeakToChat
        speakToChat = bridge.speakToChat
        hasAdaptiveVolume = bridge.hasAdaptiveVolume
        adaptiveVolume = bridge.adaptiveVolume
        firmware = bridge.firmware ?? ""
        codec = bridge.codec ?? ""
    }

    private func readAmbientFromBridge() {
        mode = SonyAmbientMode(rawValue: bridge.mode.rawValue) ?? .off
        let level = bridge.ambientLevel
        if level > 0 { ambientLevel = level }
        focusOnVoice = bridge.focusOnVoice
    }

    private func readBatteryFromBridge() {
        batteryLevel = bridge.batteryLevel
        batteryCharging = bridge.batteryCharging
        hasDualBattery = bridge.hasDualBattery
        batteryLeft = bridge.batteryLeft
        batteryRight = bridge.batteryRight
        batteryCase = bridge.batteryCase
    }

    // MARK: - Dynamic Island Notices

    private func emitAlertsIfNeeded() {
        guard !awaitingInitialStatus else { return }
        let language = L10n.shared.language
        let locale = language.formattingLocale()
        let text = FeatureStrings.notchHeadphones(language)
        let snapshot = currentSnapshot
        let alerts = transitionDetector.process(snapshot, batterySummary: snapshot.formattedBattery(text, locale: locale))
        guard active, NotchHeadphonesSupport.isEnabled() else { return }
        for alert in alerts {
            post(alert, text: text, locale: locale)
        }
    }

    private func post(_ alert: SonyHeadphonesAlert, text: NotchHeadphonesStrings, locale: Locale) {
        let defaults = UserDefaults.standard
        let notch = NotchService.shared
        guard !notch.expanded, notch.captureControls == nil else { return }

        switch alert {
        case .connected(let device, let batterySummary):
            guard defaults.object(forKey: DefaultsKey.notchHeadphonesConnectionAlerts) as? Bool ?? true else { return }
            let name = device.isEmpty ? text.title : device
            let detail = batterySummary ?? text.connected
            notch.show(NotchNotice(event: .headphones, title: name, detail: detail, symbol: "headphones"))

        case .disconnected(let device):
            guard defaults.object(forKey: DefaultsKey.notchHeadphonesConnectionAlerts) as? Bool ?? true else { return }
            let name = device.isEmpty ? text.title : device
            notch.show(NotchNotice(event: .headphones, title: name, detail: text.disconnected, symbol: "headphones"))

        case .modeChanged(let device, let mode, let level, _):
            guard defaults.object(forKey: DefaultsKey.notchHeadphonesModeAlerts) as? Bool ?? true else { return }
            let title = mode.title(text)
            let detail: String
            if mode == .ambientSound {
                detail = "\(text.level) \(level)"
            } else {
                detail = device.isEmpty ? text.title : device
            }
            notch.show(NotchNotice(event: .headphones, title: title, detail: detail, symbol: mode.symbol))

        case .lowBattery(let device, let percent):
            guard defaults.object(forKey: DefaultsKey.notchHeadphonesLowBatteryAlerts) as? Bool ?? true else { return }
            let name = device.isEmpty ? text.title : device
            let pctText = (Double(percent) / 100).formatted(.percent.precision(.fractionLength(0)).locale(locale))
            notch.show(NotchNotice(
                event: .headphones,
                title: name,
                detail: "\(text.lowBattery) · \(pctText)",
                symbol: "battery.25percent",
                level: Double(percent) / 100.0
            ))

        case .featureToggled(let feature, let enabled):
            guard defaults.object(forKey: DefaultsKey.notchHeadphonesFeatureAlerts) as? Bool ?? true else { return }
            let title: String
            let symbol: String
            switch feature {
            case .speakToChat:
                title = text.speakToChat
                symbol = enabled ? "person.wave.2.fill" : "person.wave.2"
            case .focusOnVoice:
                title = text.focusOnVoice
                symbol = "waveform.and.person.filled"
            case .dsee:
                title = text.dsee
                symbol = "waveform.badge.plus"
            case .adaptiveVolume:
                title = text.adaptiveVolume
                symbol = "speaker.wave.2.bubble.fill"
            }
            notch.show(NotchNotice(
                event: .headphones,
                title: title,
                detail: enabled ? text.onState : text.offState,
                symbol: symbol
            ))

        case .equalizerPresetChanged(let preset):
            guard defaults.object(forKey: DefaultsKey.notchHeadphonesFeatureAlerts) as? Bool ?? true else { return }
            notch.show(NotchNotice(
                event: .headphones,
                title: text.equalizer,
                detail: preset.title(text),
                symbol: "slider.vertical.3"
            ))
        }
    }
}
