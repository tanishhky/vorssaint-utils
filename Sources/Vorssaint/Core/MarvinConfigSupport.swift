// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import CryptoKit
import Foundation

/// Marvin's settings as one plain JSON file, `~/.config/marvin/config.json`,
/// that a person or an agent edits and the running app applies live. This is
/// the pure half: where the file lives, how preferences become JSON and back,
/// and which keys an edit may touch. The app half watches and writes it.
///
/// The document:
///
///     {
///       "marvin": 1,
///       "features": { "commandBar": true, ... },
///       "island": { "overview": { "grid": true, "columns": 4, ..., "tiles": [...] } },
///       "settings": { "<any exported preference>": value, ... }
///     }
///
/// Features are the Features page's switches. The overview is the island's
/// home grid. Settings holds every other preference a settings backup
/// carries, under its own key. A file with `"partial": true` is applied but
/// never rewritten, for dotfiles that pin only a few values.
enum MarvinConfigSupport {
    static let formatVersion = 1
    static let versionKey = "marvin"
    static let partialKey = "partial"
    static let featuresKey = "features"
    static let islandKey = "island"
    static let overviewKey = "overview"
    static let settingsKey = "settings"
    static let aboutKey = "about"
    static let omittedKey = "$omitted"
    static let largeDataLimit = 16 * 1024
    static let about = "Marvin's settings. Save this file and the running app applies it within a second. "
        + "Run `marvin describe` for every key, its type and default, or see AGENTS.md."

    // MARK: Paths

    /// `$MARVIN_CONFIG_DIR`, else `$XDG_CONFIG_HOME/marvin`, else
    /// `~/.config/marvin`. The Developer build keeps its own folder.
    static func directory(environment: [String: String] = ProcessInfo.processInfo.environment,
                          home: URL = FileManager.default.homeDirectoryForCurrentUser,
                          isDeveloperBuild: Bool = AppInfo.isDeveloperBuild) -> URL {
        if let explicit = environment["MARVIN_CONFIG_DIR"], explicit.hasPrefix("/") {
            return URL(fileURLWithPath: explicit, isDirectory: true)
        }
        var base = home.appendingPathComponent(".config", isDirectory: true)
        if let xdg = environment["XDG_CONFIG_HOME"], xdg.hasPrefix("/") {
            base = URL(fileURLWithPath: xdg, isDirectory: true)
        }
        return base.appendingPathComponent(isDeveloperBuild ? "marvin-dev" : "marvin", isDirectory: true)
    }

    static func configURL(in directory: URL = directory()) -> URL {
        directory.appendingPathComponent("config.json")
    }

    /// What the running app reports about itself, rewritten as it changes.
    static func stateURL(in directory: URL = directory()) -> URL {
        directory.appendingPathComponent("state.json")
    }

    // MARK: Key sets

    /// The island's home grid, in the file's own names.
    static let overviewKeys: [(name: String, key: String)] = [
        ("grid", DefaultsKey.notchOverviewGrid),
        ("columns", DefaultsKey.notchOverviewColumns),
        ("rowHeight", DefaultsKey.notchOverviewRowHeight),
        ("spacing", DefaultsKey.notchOverviewSpacing),
        ("dense", DefaultsKey.notchOverviewDense),
        ("levelsInTopRow", DefaultsKey.notchOverviewLevelsInTopRow),
        ("maxRows", DefaultsKey.notchOverviewMaxRows),
    ]

    /// Keys the file's island section owns, so settings does not repeat them.
    static var islandOwnedKeys: Set<String> {
        Set(overviewKeys.map(\.key)).union([DefaultsKey.notchOverviewSpans, DefaultsKey.notchControlOrder,
                                            DefaultsKey.notchHiddenControls])
    }

    /// Every key the file may set: what a backup carries, the grid, and the
    /// two switches for this file and the control channel.
    static func allowedKeys() -> Set<String> {
        SettingsBackupSupport.exportKeys().union(islandOwnedKeys)
            .union([DefaultsKey.marvinControlEnabled, DefaultsKey.marvinConfigSyncEnabled])
    }

    static func featureKeys() -> [String: AppFeature] {
        Dictionary(uniqueKeysWithValues: AppFeature.allCases.map { ($0.availabilityKey, $0) })
    }

    // MARK: Building the document

    /// The whole document from the current preferences.
    static func document(valueFor: (String) -> Any?) -> [String: Any] {
        var features: [String: Any] = [:]
        for feature in AppFeature.allCases {
            features[feature.rawValue] = (valueFor(feature.availabilityKey) as? Bool) ?? false
        }
        var overview: [String: Any] = [:]
        for (name, key) in overviewKeys {
            if let value = valueFor(key) { overview[name] = jsonValue(value) }
        }
        overview["tiles"] = tiles(valueFor: valueFor)
        var settings: [String: Any] = [:]
        let skipped = islandOwnedKeys.union(featureKeys().keys)
        for key in allowedKeys().subtracting(skipped) {
            if let value = valueFor(key) { settings[key] = jsonValue(value) }
        }
        return [
            aboutKey: about,
            versionKey: formatVersion,
            featuresKey: features,
            islandKey: [overviewKey: overview],
            settingsKey: settings,
        ]
    }

    /// Every control in its saved order, with whether it is hidden and its
    /// span where one was chosen.
    static func tiles(valueFor: (String) -> Any?) -> [[String: Any]] {
        let stored = ((valueFor(DefaultsKey.notchControlOrder) as? String) ?? "")
            .split(separator: ",").compactMap { NotchControlItem(rawValue: String($0)) }
        var seen = Set<NotchControlItem>()
        let order = (stored + NotchControlItem.allCases).filter { seen.insert($0).inserted }
        let hidden = Set(((valueFor(DefaultsKey.notchHiddenControls) as? String) ?? NotchControlItem.defaultHidden)
            .split(separator: ",").map(String.init))
        let spans = NotchOverviewGrid.parseSpans((valueFor(DefaultsKey.notchOverviewSpans) as? String) ?? "")
        return order.map { item in
            var tile: [String: Any] = ["id": item.rawValue, "hidden": hidden.contains(item.rawValue)]
            if let span = spans[item] { tile["span"] = span.text }
            return tile
        }
    }

    static func data(for document: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(document) else { return nil }
        let data = try? JSONSerialization.data(withJSONObject: document,
                                               options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return data.map { $0 + Data("\n".utf8) }
    }

    // MARK: Values

    /// A preference value as JSON. Data that holds JSON reads as that JSON,
    /// other data as base64, dates as ISO 8601.
    static func jsonValue(_ value: Any) -> Any {
        switch value {
        case let data as Data:
            if let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
               !(object is NSNull), data.first.map({ $0 == UInt8(ascii: "{") || $0 == UInt8(ascii: "[") }) == true {
                return ["$json": object]
            }
            // Big binary values (pictures inside presets) would bury the
            // readable settings; they stay as they are on this Mac.
            if data.count > largeDataLimit { return [omittedKey: data.count] }
            return ["$data": data.base64EncodedString()]
        case let date as Date:
            return ["$date": ISO8601DateFormatter().string(from: date)]
        case let array as [Any]:
            return array.map(jsonValue)
        case let dictionary as [String: Any]:
            return dictionary.mapValues(jsonValue)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number }
            return number.doubleValue.isFinite ? number : 0
        default:
            return value
        }
    }

    /// Back to a preference value, shaped like the registered default where
    /// there is one: a whole number for an integer, a double for a double.
    static func preferenceValue(_ value: Any, key: String) -> Any? {
        if let wrapper = value as? [String: Any], wrapper.count == 1 {
            if let object = wrapper["$json"] {
                return try? JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed, .sortedKeys])
            }
            if let text = wrapper["$data"] as? String { return Data(base64Encoded: text) }
            if let text = wrapper["$date"] as? String { return ISO8601DateFormatter().date(from: text) }
        }
        if value is NSNull { return nil }
        let expected = Defaults.registeredDefaults[key]
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            if expected is Int {
                let double = number.doubleValue
                guard double.isFinite, double.rounded() == double else { return nil }
                return Int(double)
            }
            if expected is Double { return number.doubleValue }
        }
        if let array = value as? [Any] { return array.compactMap { preferenceValue($0, key: "") } }
        if let dictionary = value as? [String: Any] { return dictionary.compactMapValues { preferenceValue($0, key: "") } }
        return value
    }

    /// Two preference values say the same thing: JSON-bearing data compares
    /// by its content, everything else as plist objects.
    static func same(_ lhs: Any?, _ rhs: Any?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case (nil, _), (_, nil): return false
        case let (left as Data, right as Data):
            if left == right { return true }
            guard let a = try? JSONSerialization.jsonObject(with: left, options: [.fragmentsAllowed]) as? NSObject,
                  let b = try? JSONSerialization.jsonObject(with: right, options: [.fragmentsAllowed]) as? NSObject
            else { return false }
            return a == b
        default:
            return (lhs as? NSObject) == (rhs as? NSObject)
        }
    }

    // MARK: Reading a document

    struct Changes {
        /// Feature switches to flip, by feature.
        var features: [AppFeature: Bool] = [:]
        /// Preference keys to write; NSNull removes the saved value.
        var settings: [String: Any] = [:]
        var errors: [String] = []
        var partial = false
        var isEmpty: Bool { features.isEmpty && settings.isEmpty }
    }

    /// What a document asks for, against what the preferences say now. Keys
    /// the document leaves out are left alone; unknown keys and values of
    /// the wrong shape are reported and skipped, never written.
    static func changes(from document: [String: Any], valueFor: (String) -> Any?) -> Changes {
        var result = Changes()
        result.partial = document[partialKey] as? Bool == true
        if let version = document[versionKey] as? Int, version > formatVersion {
            result.errors.append("file format \(version) is newer than this build reads (\(formatVersion))")
            return result
        }
        let allowed = allowedKeys()

        if let features = document[featuresKey] as? [String: Any] {
            for (name, value) in features {
                guard let feature = AppFeature(rawValue: name) else {
                    result.errors.append("features.\(name): no such feature"); continue
                }
                guard let on = value as? NSNumber, CFGetTypeID(on) == CFBooleanGetTypeID() else {
                    result.errors.append("features.\(name): expected true or false"); continue
                }
                if (valueFor(feature.availabilityKey) as? Bool ?? false) != on.boolValue {
                    result.features[feature] = on.boolValue
                }
            }
        } else if document[featuresKey] != nil {
            result.errors.append("features: expected an object")
        }

        var incoming: [String: Any] = [:]
        if let island = document[islandKey] as? [String: Any],
           let overview = island[overviewKey] as? [String: Any] {
            let names = Dictionary(uniqueKeysWithValues: overviewKeys.map { ($0.name, $0.key) })
            for (name, value) in overview where name != "tiles" {
                guard let key = names[name] else {
                    result.errors.append("island.overview.\(name): unknown; expected one of "
                                         + overviewKeys.map(\.name).joined(separator: ", ") + ", tiles")
                    continue
                }
                incoming[key] = value
            }
            if let tiles = overview["tiles"] {
                switch tileSettings(tiles, valueFor: valueFor) {
                case .success(let values): incoming.merge(values) { $1 }
                case .failure(let error): result.errors.append("island.overview.tiles: \(error.message)")
                }
            }
        }

        if let settings = document[settingsKey] as? [String: Any] {
            for (key, value) in settings {
                if featureKeys()[key] != nil {
                    result.errors.append("settings.\(key): set features under \"features\" instead"); continue
                }
                incoming[key] = value
            }
        } else if document[settingsKey] != nil {
            result.errors.append("settings: expected an object")
        }

        for (key, raw) in incoming {
            guard allowed.contains(key) else {
                result.errors.append("\(key): not a setting this build exports"); continue
            }
            if let wrapper = raw as? [String: Any], wrapper[omittedKey] != nil { continue }
            if raw is NSNull {
                if valueFor(key) != nil { result.settings[key] = NSNull() }
                continue
            }
            guard let value = preferenceValue(raw, key: key),
                  SettingsBackupSupport.valueLooksRight(key, value),
                  SettingsBackupSupport.configOverrides(from: [key: value])[key] != nil
            else {
                let expected = Defaults.registeredDefaults[key].map { " (expected \(typeName($0)))" } ?? ""
                result.errors.append("\(key): value has the wrong type\(expected)"); continue
            }
            if !same(value, valueFor(key)) { result.settings[key] = value }
        }
        return result
    }

    struct TileError: Error { let message: String }

    /// The tile list as the three preferences it stands for: the order, the
    /// hidden list and the spans. Tiles left out keep their place after the
    /// listed ones.
    static func tileSettings(_ value: Any, valueFor: (String) -> Any?) -> Result<[String: Any], TileError> {
        guard let list = value as? [Any] else { return .failure(TileError(message: "expected a list")) }
        var order: [NotchControlItem] = []
        var hidden = Set(((valueFor(DefaultsKey.notchHiddenControls) as? String) ?? NotchControlItem.defaultHidden)
            .split(separator: ",").map(String.init))
        var spans = NotchOverviewGrid.parseSpans((valueFor(DefaultsKey.notchOverviewSpans) as? String) ?? "")
        for entry in list {
            let tile: [String: Any]
            if let id = entry as? String { tile = ["id": id] }
            else if let object = entry as? [String: Any] { tile = object }
            else { return .failure(TileError(message: "each tile is an id or {\"id\": ...}")) }
            guard let id = tile["id"] as? String, let item = NotchControlItem(rawValue: id) else {
                return .failure(TileError(message: "unknown tile \(tile["id"] ?? "nil"); known: "
                                          + NotchControlItem.allCases.map(\.rawValue).joined(separator: ", ")))
            }
            guard !order.contains(item) else { return .failure(TileError(message: "\(id) is listed twice")) }
            order.append(item)
            if let flag = tile["hidden"] as? NSNumber {
                if flag.boolValue { hidden.insert(id) } else { hidden.remove(id) }
            }
            if tile.keys.contains("span") {
                if tile["span"] is NSNull || tile["span"] as? String == "auto" { spans[item] = nil }
                else if let text = tile["span"] as? String, let span = NotchOverviewSpan(text) { spans[item] = span }
                else { return .failure(TileError(message: "\(id).span: expected \"COLSxROWS\" such as \"2x1\", \"auto\" or null")) }
            }
        }
        let rest = NotchControlItem.allCases.filter { !order.contains($0) }
        let hiddenList = NotchControlItem.allCases.map(\.rawValue).filter { hidden.contains($0) }
        return .success([
            DefaultsKey.notchControlOrder: (order + rest).map(\.rawValue).joined(separator: ","),
            DefaultsKey.notchHiddenControls: hiddenList.joined(separator: ","),
            DefaultsKey.notchOverviewSpans: NotchOverviewGrid.encodeSpans(spans),
        ])
    }

    static func typeName(_ value: Any) -> String {
        switch value {
        case is Bool: return "true/false"
        case is Int: return "integer"
        case is Double: return "number"
        case is String: return "string"
        case is [Any]: return "list"
        case is [String: Any]: return "object"
        case is Data: return "data"
        default: return "value"
        }
    }

    // MARK: Writing

    /// Where the app records the digest of the file it last wrote, so a file
    /// nobody touched since is never read back as an edit.
    static let lastWrittenDigestKey = "marvinConfigLastWrittenDigest"

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Writes the changes straight into preferences. The running app also runs
    /// each flipped feature's switch; this alone is what the CLI does while
    /// the app is closed, and the next launch picks it up.
    static func write(_ changes: Changes, to defaults: UserDefaults) {
        for (key, value) in changes.settings {
            if value is NSNull { defaults.removeObject(forKey: key) } else { defaults.set(value, forKey: key) }
        }
        for (feature, on) in changes.features {
            defaults.set(on, forKey: feature.availabilityKey)
        }
    }

    /// `patch` laid over `base`: objects merge key by key, anything else
    /// (lists included) is replaced whole.
    static func merge(_ base: [String: Any], _ patch: [String: Any]) -> [String: Any] {
        var result = base
        for (key, value) in patch {
            if let inner = value as? [String: Any], let existing = result[key] as? [String: Any] {
                result[key] = merge(existing, inner)
            } else {
                result[key] = value
            }
        }
        return result
    }

    /// Lines that say what changed, for replies and the state file.
    static func summary(of changes: Changes) -> [String] {
        let features = changes.features.sorted { $0.key.rawValue < $1.key.rawValue }
            .map { "features.\($0.key.rawValue) = \($0.value)" }
        let settings = changes.settings.keys.sorted().map { key -> String in
            let value = changes.settings[key]!
            if value is NSNull { return "\(key) reset to its default" }
            let json = jsonValue(value)
            if let data = try? JSONSerialization.data(withJSONObject: json, options: [.fragmentsAllowed, .sortedKeys]),
               let text = String(data: data, encoding: .utf8), text.count <= 120 {
                return "\(key) = \(text)"
            }
            return "\(key) changed"
        }
        return features + settings
    }

    // MARK: Paths into the document, for `marvin get` and `marvin set`

    /// `features.commandBar`, `island.overview.columns` or a bare setting key.
    static func resolve(path: String) -> (key: String, feature: AppFeature?)? {
        let parts = path.split(separator: ".", maxSplits: 2).map(String.init)
        if parts.count == 2, parts[0] == featuresKey, let feature = AppFeature(rawValue: parts[1]) {
            return (feature.availabilityKey, feature)
        }
        if parts.count == 3, parts[0] == islandKey, parts[1] == overviewKey,
           let key = overviewKeys.first(where: { $0.name == parts[2] })?.key {
            return (key, nil)
        }
        let bare = parts.count == 2 && parts[0] == settingsKey ? parts[1] : path
        if let feature = featureKeys()[bare] { return (bare, feature) }
        if let feature = AppFeature(rawValue: bare) { return (feature.availabilityKey, feature) }
        return allowedKeys().contains(bare) ? (bare, nil) : nil
    }
}
