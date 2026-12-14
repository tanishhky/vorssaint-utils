// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import Foundation

/// The running app's side of Marvin's agent surface:
///
/// - keeps `config.json` and the preferences in step both ways: an edit to
///   the file is applied within a second, and a change made in the app is
///   written back to the file;
/// - writes `state.json`, what the app reports about itself;
/// - answers `marvin` requests sent as distributed notifications;
/// - handles `marvin://` links for the island and windows.
///
/// A file that does not parse is never overwritten: the error goes into
/// `state.json` and the file waits for a fix.
final class MarvinControl {
    static let shared = MarvinControl()

    private let defaults = UserDefaults.standard
    private let fileManager = FileManager.default
    private var directory: URL { MarvinConfigSupport.directory() }
    private var configURL: URL { MarvinConfigSupport.configURL(in: directory) }
    private var stateURL: URL { MarvinConfigSupport.stateURL(in: directory) }

    private var started = false
    private var requestObserver: NSObjectProtocol?
    /// Set while the app writes preferences on the file's behalf, so the
    /// writes do not bounce straight back into the file.
    private var applying = false
    private var directorySource: DispatchSourceFileSystemObject?
    private var pollTimer: Timer?
    private var writeWork: DispatchWorkItem?
    private var fileStamp: Date?
    private var lastApply: [String: Any] = [:]
    private var lastError: String?
    private var partial = false

    private var syncEnabled: Bool { defaults.bool(forKey: DefaultsKey.marvinConfigSyncEnabled) }
    private var controlEnabled: Bool { defaults.bool(forKey: DefaultsKey.marvinControlEnabled) }

    // MARK: Lifecycle

    func start() {
        guard !started, Bundle.main.bundleIdentifier != nil else { return }
        started = true
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            self?.preferencesChanged()
        }
        updateListening()
        if syncEnabled { startSync() }
        writeState()
    }

    private func startSync() {
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: configURL.path) {
            readFile(force: false)
        } else {
            writeConfig()
        }
        watch()
    }

    private func stopSync() {
        directorySource?.cancel()
        directorySource = nil
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func updateListening() {
        let center = DistributedNotificationCenter.default()
        if controlEnabled, requestObserver == nil {
            requestObserver = center.addObserver(forName: MarvinControlSupport.requestName(), object: nil,
                                                 queue: .main) { [weak self] notification in
                self?.receive(notification)
            }
        } else if !controlEnabled, let observer = requestObserver {
            center.removeObserver(observer)
            requestObserver = nil
        }
    }

    // MARK: Watching the file

    private func watch() {
        stopSync()
        let descriptor = open(directory.path, O_EVTONLY)
        if descriptor >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                                                                   eventMask: [.write, .rename, .delete, .extend],
                                                                   queue: .main)
            source.setEventHandler { [weak self] in
                self?.fileMayHaveChanged()
            }
            source.setCancelHandler { close(descriptor) }
            source.resume()
            directorySource = source
        }
        // Editors that save through a temporary file in another folder, and
        // folders on synced volumes, do not always raise the event above.
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            self?.fileMayHaveChanged()
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func fileMayHaveChanged() {
        let stamp = (try? fileManager.attributesOfItem(atPath: configURL.path))?[.modificationDate] as? Date
        guard stamp != fileStamp else { return }
        fileStamp = stamp
        // Let an editor finish writing before reading.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.readFile(force: false)
        }
    }

    /// Reads the file and applies what changed. `force` reads it even when it
    /// is the copy the app wrote last.
    @discardableResult
    private func readFile(force: Bool) -> [String: Any] {
        guard let data = try? Data(contentsOf: configURL) else {
            // Deleted: write a fresh one, the same as the first launch.
            if syncEnabled, !fileManager.fileExists(atPath: configURL.path) { writeConfig() }
            return ["ok": true, "changed": []]
        }
        fileStamp = (try? fileManager.attributesOfItem(atPath: configURL.path))?[.modificationDate] as? Date
        let digest = MarvinConfigSupport.digest(data)
        if !force, digest == defaults.string(forKey: MarvinConfigSupport.lastWrittenDigestKey) {
            return ["ok": true, "changed": []]
        }
        let document: [String: Any]
        do {
            guard let object = try JSONSerialization.jsonObject(with: data, options: [.json5Allowed]) as? [String: Any] else {
                return fail("config.json: the top level must be an object")
            }
            document = object
        } catch {
            let detail = (error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? error.localizedDescription
            return fail("config.json is not valid JSON, so nothing was applied and the file was left as is: \(detail)")
        }
        let result = apply(document, source: "config.json")
        partial = document[MarvinConfigSupport.partialKey] as? Bool == true
        // Normalize the file: every key, current values, sorted. A partial
        // file is the owner's and is left exactly as written.
        if !partial, (result["errors"] as? [String])?.isEmpty ?? true {
            writeConfig(immediately: true)
        } else {
            defaults.set(digest, forKey: MarvinConfigSupport.lastWrittenDigestKey)
        }
        return result
    }

    private func fail(_ message: String) -> [String: Any] {
        lastError = message
        lastApply = ["at": ISO8601DateFormatter().string(from: Date()), "source": "config.json",
                     "changed": [], "errors": [message]]
        writeState()
        return ["ok": false, "error": message]
    }

    // MARK: Applying

    /// Applies a full or partial document and reports what changed. Features
    /// go through the app's own switch, so turning one off tears it down and
    /// turning one on starts it, exactly as on the Features page.
    @discardableResult
    func apply(_ document: [String: Any], source: String) -> [String: Any] {
        let changes = MarvinConfigSupport.changes(from: document, valueFor: { defaults.object(forKey: $0) })
        let summary = MarvinConfigSupport.summary(of: changes)
        var errors = changes.errors
        if !changes.isEmpty {
            applying = true
            for (key, value) in changes.settings {
                if value is NSNull { defaults.removeObject(forKey: key) } else { defaults.set(value, forKey: key) }
            }
            let on = changes.features.filter(\.value).map(\.key).sorted { $0.rawValue < $1.rawValue }
            let off = changes.features.filter { !$0.value }.map(\.key).sorted { $0.rawValue < $1.rawValue }
            if !off.isEmpty { FeatureRuntime.shared.setAvailable(off, false) }
            if !on.isEmpty { FeatureRuntime.shared.setAvailable(on, true) }
            for feature in on where !feature.isAvailable {
                errors.append("features.\(feature.rawValue): this Mac cannot run it, so it stays off")
            }
            // Settings read at start-up by a feature's service take effect when
            // its switch runs again; every switch is safe to run twice.
            FeatureRuntime.shared.sync(AppFeature.allCases)
            if AppFeature.notch.isAvailable { NotchService.shared.syncWithPreferences() }
            if changes.settings.keys.contains(DefaultsKey.marvinControlEnabled) { updateListening() }
            if changes.settings.keys.contains(DefaultsKey.marvinConfigSyncEnabled) {
                syncEnabled ? startSync() : stopSync()
            }
            applying = false
        }
        lastError = errors.first
        lastApply = ["at": ISO8601DateFormatter().string(from: Date()), "source": source,
                     "changed": summary, "errors": errors]
        writeState()
        return ["ok": errors.isEmpty, "changed": summary, "errors": errors]
    }

    // MARK: Writing back

    private func preferencesChanged() {
        guard !applying else { return }
        writeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.writeConfig()
            self?.writeState()
        }
        writeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    /// Writes the whole document when it differs from the file. A file the
    /// owner edited since the last write is read first, so an edit is never
    /// lost to a write racing it.
    private func writeConfig(immediately: Bool = false) {
        guard syncEnabled, !partial else { return }
        if !immediately, let data = try? Data(contentsOf: configURL),
           MarvinConfigSupport.digest(data) != defaults.string(forKey: MarvinConfigSupport.lastWrittenDigestKey) {
            readFile(force: false)
            return
        }
        let document = MarvinConfigSupport.document(valueFor: { defaults.object(forKey: $0) })
        guard let data = MarvinConfigSupport.data(for: document) else { return }
        if let current = try? Data(contentsOf: configURL), current == data { return }
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: configURL, options: .atomic)
            defaults.set(MarvinConfigSupport.digest(data), forKey: MarvinConfigSupport.lastWrittenDigestKey)
            fileStamp = (try? fileManager.attributesOfItem(atPath: configURL.path))?[.modificationDate] as? Date
        } catch {
            lastError = "could not write \(configURL.path): \(error.localizedDescription)"
        }
    }

    // MARK: State

    func stateDocument() -> [String: Any] {
        let strings = L10n.shared.s
        let hub = FeatureStrings.hub(L10n.shared.language)
        let features = AppFeature.allCases.map { feature -> [String: Any] in
            var row: [String: Any] = ["id": feature.rawValue, "title": feature.hubTitle(strings, hub: hub),
                                      "group": feature.group.rawValue, "on": feature.isAvailable,
                                      "supported": feature.isHardwareSupported]
            if feature.isAvailable { row["description"] = feature.hubDescription(hub) }
            return row
        }
        var island: [String: Any] = ["enabled": AppFeature.notch.isAvailable,
                                     "sections": NotchModule.allCases.map(\.rawValue)]
        if AppFeature.notch.isAvailable {
            let service = NotchService.shared
            island["expanded"] = service.expanded
            island["selected"] = service.selected.rawValue
            island["shownSections"] = service.modules.map(\.rawValue)
        }
        let settings = NotchOverviewGrid.settings(in: defaults)
        let controls = NotchSupport.controls(in: defaults)
        let layout = NotchOverviewGrid.layout(items: NotchOverviewGrid.gridItems(controls: controls, bandLevels: 0),
                                              settings: settings)
        island["overview"] = [
            "grid": settings.enabled, "columns": settings.columns, "rowHeight": Double(settings.rowHeight),
            "spacing": Double(settings.spacing), "dense": settings.dense, "maxRows": settings.maxRows,
            "levelsInTopRow": settings.levelsInTopRow, "rows": layout.rows,
            "placements": layout.placements.map {
                ["id": $0.item.rawValue, "column": $0.column, "row": $0.row, "span": $0.span.text] as [String: Any]
            },
            "tiles": MarvinConfigSupport.tiles(valueFor: { defaults.object(forKey: $0) }),
        ]
        return [
            "about": "Written by the running Marvin app; read-only. Change things through config.json or `marvin`.",
            "app": ["name": AppInfo.name, "version": AppInfo.version, "pid": Int(ProcessInfo.processInfo.processIdentifier),
                    "bundleIdentifier": Bundle.main.bundleIdentifier ?? "", "developerBuild": AppInfo.isDeveloperBuild,
                    "bundlePath": Bundle.main.bundlePath],
            "control": ["enabled": controlEnabled, "protocol": MarvinControlSupport.protocolVersion,
                        "request": MarvinControlSupport.requestName().rawValue,
                        "response": MarvinControlSupport.responseName().rawValue,
                        "urlScheme": AppInfo.isDeveloperBuild ? "marvin-dev" : "marvin"],
            "config": ["path": configURL.path, "sync": syncEnabled, "partial": partial,
                       "lastApply": lastApply, "error": lastError ?? NSNull()],
            "features": features,
            "island": island,
            "updated": ISO8601DateFormatter().string(from: Date()),
        ]
    }

    private func writeState() {
        guard started else { return }
        let document = MarvinControlSupport.sanitized(stateDocument())
        guard let data = MarvinConfigSupport.data(for: document) else { return }
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: stateURL, options: .atomic)
    }

    // MARK: Requests

    private func receive(_ notification: Notification) {
        guard let text = notification.userInfo?[MarvinControlSupport.payloadKey] as? String,
              let request = MarvinControlSupport.decode(text),
              let id = request["id"] as? String else { return }
        let args = request["args"] as? [String: Any] ?? [:]
        var reply = handle(command: request["command"] as? String ?? "", args: args)
        reply["id"] = id
        guard let payload = MarvinControlSupport.encode(MarvinControlSupport.sanitized(reply)) else { return }
        DistributedNotificationCenter.default().postNotificationName(
            MarvinControlSupport.responseName(), object: nil,
            userInfo: [MarvinControlSupport.payloadKey: payload], deliverImmediately: true)
    }

    func handle(command: String, args: [String: Any]) -> [String: Any] {
        guard let command = MarvinControlSupport.Command(rawValue: command) else {
            return ["ok": false, "error": "unknown command \(command)"]
        }
        switch command {
        case .ping:
            return ["ok": true, "name": AppInfo.name, "version": AppInfo.version,
                    "pid": Int(ProcessInfo.processInfo.processIdentifier)]
        case .status:
            writeState()
            return ["ok": true, "state": stateDocument(), "statePath": stateURL.path]
        case .apply:
            guard let document = args["document"] as? [String: Any] else {
                return ["ok": false, "error": "apply needs a document"]
            }
            let result = apply(document, source: args["source"] as? String ?? "marvin")
            writeConfig(immediately: true)
            return result
        case .island:
            return island(args)
        case .grid:
            return island(["action": MarvinControlSupport.IslandAction.edit.rawValue])
        case .settings:
            (NSApp.delegate as? AppDelegate)?.openSettingsWindow()
            return ["ok": true]
        case .commandBar:
            guard AppFeature.commandBar.isAvailable else {
                return ["ok": false, "error": "the Command Bar is off; `marvin feature on commandBar`"]
            }
            CommandBarService.shared.show()
            return ["ok": true]
        case .configReload:
            return readFile(force: true)
        case .configWrite:
            writeConfig(immediately: true)
            return ["ok": true, "path": configURL.path]
        case .restart:
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { FeatureRuntime.shared.relaunchApp() }
            return ["ok": true]
        }
    }

    private func island(_ args: [String: Any]) -> [String: Any] {
        guard AppFeature.notch.isAvailable else {
            return ["ok": false, "error": "the Dynamic Island is off; `marvin feature on notch`"]
        }
        guard let action = (args["action"] as? String).flatMap(MarvinControlSupport.IslandAction.init(rawValue:)) else {
            return ["ok": false, "error": "island needs an action: open, close, toggle, sections or edit"]
        }
        let service = NotchService.shared
        switch action {
        case .open:
            let module = (args["module"] as? String).flatMap(NotchModule.init(rawValue:))
            service.open(module, pinned: args["pin"] as? Bool ?? false)
        case .close: service.collapse()
        case .toggle: service.toggle()
        case .sections:
            if !service.expanded { service.open() }
            service.toggleSections()
        case .edit:
            if !defaults.bool(forKey: DefaultsKey.notchOverviewGrid) {
                defaults.set(true, forKey: DefaultsKey.notchOverviewGrid)
            }
            service.open(.controls, pinned: true)
            NotchOverviewEditor.shared.editing = true
        }
        return ["ok": true, "expanded": service.expanded, "selected": service.selected.rawValue]
    }

    // MARK: Links

    /// `marvin://island/open/music`, `marvin://island/close`,
    /// `marvin://island/edit`, `marvin://settings`, `marvin://commandbar`,
    /// `marvin://config/reload`. Links only move things on screen and reread
    /// the file; changing a setting takes the file or the command line, so a
    /// web page cannot flip one through a link.
    func handle(url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "marvin" || scheme == "marvin-dev" else { return false }
        let parts = ([url.host ?? ""] + url.pathComponents.filter { $0 != "/" }).filter { !$0.isEmpty }
        switch parts.first {
        case "island":
            var args: [String: Any] = ["action": parts.count > 1 ? parts[1] : "toggle"]
            if parts.count > 2 { args["module"] = parts[2] }
            _ = island(args)
        case "grid": _ = island(["action": "edit"])
        case "settings": _ = handle(command: "settings", args: [:])
        case "commandbar": _ = handle(command: "commandbar", args: [:])
        case "config" where parts.dropFirst().first == "reload": _ = readFile(force: true)
        default: return false
        }
        return true
    }
}
