// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import Foundation

/// `Marvin.app/Contents/MacOS/Marvin ctl ...`, which the `marvin` script
/// runs. It starts no window and no menu bar item. Reads come straight from
/// preferences; changes go through the running app so each feature's own
/// switch runs, and straight into preferences (and the config file) when the
/// app is closed, for the next launch to pick up.
enum MarvinCLI {
    static let subcommand = "ctl"

    static func isRequested(by arguments: [String]) -> Bool {
        arguments.dropFirst().first == subcommand
    }

    static func runAndExit(_ arguments: [String]) -> Never {
        let defaults = UserDefaults.standard
        // Only the in-memory defaults: the app's own migrations run at its
        // own launch, never from a command that may race it.
        defaults.register(defaults: Defaults.registeredDefaults)
        defaults.register(defaults: AppFeature.availabilityDefaults)

        var rest = Array(arguments.dropFirst(2))
        let options = MarvinControlSupport.options(in: &rest)
        let configURL = MarvinConfigSupport.configURL()
        switch MarvinControlSupport.plan(rest, options: options, defaults: defaults, configURL: configURL) {
        case .print(let text):
            print(text)
            exit(EXIT_SUCCESS)
        case .fail(let message):
            FileHandle.standardError.write(Data("marvin: \(message)\n".utf8))
            exit(EXIT_FAILURE)
        case .request(let command, let args):
            guard let reply = send(command, args) else {
                if command == .status { report(localStatus(defaults: defaults), json: true) }
                fail("\(AppInfo.name) is not running (or its control channel is off); start the app and try again")
            }
            if command == .status, !options.json, let state = reply["state"] as? [String: Any] {
                print(statusText(state))
                exit(EXIT_SUCCESS)
            }
            report(reply, json: options.json || command == .status)
        case .apply(let document, let what):
            if let reply = send(.apply, ["document": document, "source": "marvin \(what)"]) {
                report(reply, json: options.json)
            }
            report(applyLocally(document, defaults: defaults, configURL: configURL), json: options.json)
        }
    }

    // MARK: Talking to the app

    /// One request and its reply, or nil when nothing answers in time.
    static func send(_ command: MarvinControlSupport.Command, _ args: [String: Any],
                     timeout: TimeInterval = 4) -> [String: Any]? {
        let id = UUID().uuidString
        guard let payload = MarvinControlSupport.encode(["id": id, "command": command.rawValue, "args": args,
                                                         "protocol": MarvinControlSupport.protocolVersion])
        else { return nil }
        let center = DistributedNotificationCenter.default()
        var reply: [String: Any]?
        let observer = center.addObserver(forName: MarvinControlSupport.responseName(), object: nil,
                                          queue: .main) { notification in
            guard let text = notification.userInfo?[MarvinControlSupport.payloadKey] as? String,
                  let object = MarvinControlSupport.decode(text), object["id"] as? String == id else { return }
            reply = object
        }
        defer { center.removeObserver(observer) }
        // A quick ping first, so a closed app costs a fraction of a second.
        let deadline = Date().addingTimeInterval(appIsRunning() ? timeout : 0.6)
        center.postNotificationName(MarvinControlSupport.requestName(), object: nil,
                                    userInfo: [MarvinControlSupport.payloadKey: payload], deliverImmediately: true)
        while reply == nil, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        return reply
    }

    static func appIsRunning() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        let pid = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .contains { $0.processIdentifier != pid }
    }

    // MARK: Without the app

    /// Writes the change into preferences and keeps the config file in step,
    /// so the next launch reads neither as an edit to undo.
    static func applyLocally(_ document: [String: Any], defaults: UserDefaults, configURL: URL) -> [String: Any] {
        let changes = MarvinConfigSupport.changes(from: document, valueFor: { defaults.object(forKey: $0) })
        MarvinConfigSupport.write(changes, to: defaults)
        var note = "\(AppInfo.name) is not running; saved for its next launch"
        if let data = try? Data(contentsOf: configURL),
           let existing = (try? JSONSerialization.jsonObject(with: data, options: [.json5Allowed])) as? [String: Any] {
            if existing[MarvinConfigSupport.partialKey] as? Bool == true {
                // The owner's partial file wins at launch, so the change goes
                // into it too, and only the keys it was given.
                let merged = MarvinConfigSupport.merge(existing, document)
                if let out = MarvinConfigSupport.data(for: merged) {
                    try? out.write(to: configURL, options: .atomic)
                    defaults.set(MarvinConfigSupport.digest(out), forKey: MarvinConfigSupport.lastWrittenDigestKey)
                    note += " (and in your partial config.json)"
                }
            } else if MarvinConfigSupport.digest(data) == defaults.string(forKey: MarvinConfigSupport.lastWrittenDigestKey) {
                writeFullDocument(defaults: defaults, configURL: configURL)
            } else {
                note += "; config.json has edits of its own, which the app applies at launch"
            }
        } else if defaults.bool(forKey: DefaultsKey.marvinConfigSyncEnabled) {
            writeFullDocument(defaults: defaults, configURL: configURL)
        }
        defaults.synchronize()
        return ["ok": changes.errors.isEmpty, "changed": MarvinConfigSupport.summary(of: changes),
                "errors": changes.errors, "note": note]
    }

    static func writeFullDocument(defaults: UserDefaults, configURL: URL) {
        let document = MarvinConfigSupport.document(valueFor: { defaults.object(forKey: $0) })
        guard let data = MarvinConfigSupport.data(for: document) else { return }
        try? FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: configURL, options: .atomic)
        defaults.set(MarvinConfigSupport.digest(data), forKey: MarvinConfigSupport.lastWrittenDigestKey)
    }

    static func localStatus(defaults: UserDefaults) -> [String: Any] {
        ["ok": true, "running": false, "name": AppInfo.name,
         "features": AppFeature.allCases.filter { defaults.bool(forKey: $0.availabilityKey) }.map(\.rawValue),
         "config": MarvinConfigSupport.configURL().path]
    }

    // MARK: Output

    static func report(_ reply: [String: Any], json: Bool) -> Never {
        let ok = reply["ok"] as? Bool ?? false
        if json {
            print(MarvinControlSupport.render(MarvinControlSupport.sanitized(reply)) ?? "{}")
        } else {
            let changed = reply["changed"] as? [String] ?? []
            let errors = reply["errors"] as? [String] ?? (reply["error"] as? String).map { [$0] } ?? []
            if !changed.isEmpty { print(changed.joined(separator: "\n")) }
            if changed.isEmpty, errors.isEmpty, reply["changed"] != nil { print("nothing to change") }
            if let note = reply["note"] as? String { print(note) }
            if let name = reply["name"] as? String, let version = reply["version"] as? String {
                print("\(name) \(version), pid \(reply["pid"] ?? "?")")
            }
            if let path = reply["path"] as? String { print(path) }
            for error in errors { FileHandle.standardError.write(Data("marvin: \(error)\n".utf8)) }
            if changed.isEmpty, errors.isEmpty, reply["changed"] == nil, reply["name"] == nil,
               reply["path"] == nil, ok { print("ok") }
        }
        exit(ok ? EXIT_SUCCESS : EXIT_FAILURE)
    }

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("marvin: \(message)\n".utf8))
        exit(EXIT_FAILURE)
    }

    static func statusText(_ state: [String: Any]) -> String {
        var lines: [String] = []
        if let app = state["app"] as? [String: Any] {
            lines.append("\(app["name"] ?? "Marvin") \(app["version"] ?? "") running, pid \(app["pid"] ?? "?")")
        }
        if let config = state["config"] as? [String: Any] {
            lines.append("config: \(config["path"] ?? "")" + ((config["sync"] as? Bool) == false ? " (sync off)" : ""))
            if let error = config["error"] as? String { lines.append("config error: \(error)") }
        }
        let features = state["features"] as? [[String: Any]] ?? []
        let on = features.filter { $0["on"] as? Bool == true }.compactMap { $0["id"] as? String }
        lines.append("features on (\(on.count) of \(features.count)): " + on.joined(separator: ", "))
        if let island = state["island"] as? [String: Any] {
            var line = "island: " + ((island["enabled"] as? Bool) == true ? "on" : "off")
            if let expanded = island["expanded"] as? Bool { line += expanded ? ", open on \(island["selected"] ?? "")" : ", closed" }
            lines.append(line)
            if let overview = island["overview"] as? [String: Any] {
                lines.append("overview grid: " + ((overview["grid"] as? Bool) == true ? "on" : "off")
                             + ", \(overview["columns"] ?? 4) columns, \(overview["rows"] ?? 0) rows"
                             + " (`marvin grid show` draws it)")
            }
        }
        return lines.joined(separator: "\n")
    }
}
