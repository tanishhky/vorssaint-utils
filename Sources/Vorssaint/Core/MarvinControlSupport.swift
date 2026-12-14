// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation

/// The `marvin` command line and the local channel it talks to the running
/// app over. This half is pure: it turns arguments into a plan, reads what it
/// can straight from preferences, and builds the partial config documents
/// that every change goes through. The app half answers requests.
///
/// Requests and replies travel as distributed notifications on this Mac,
/// each carrying one JSON string, so any process of the signed-in user can
/// drive Marvin and nothing leaves the machine.
enum MarvinControlSupport {
    static let protocolVersion = 1

    static func requestName(developer: Bool = AppInfo.isDeveloperBuild) -> Notification.Name {
        Notification.Name("com.vorssaint.marvin.request" + (developer ? ".dev" : ""))
    }

    static func responseName(developer: Bool = AppInfo.isDeveloperBuild) -> Notification.Name {
        Notification.Name("com.vorssaint.marvin.response" + (developer ? ".dev" : ""))
    }

    /// The single userInfo key; its value is a JSON object as a string.
    static let payloadKey = "json"

    /// What the app answers. Anything else gets `ok: false`.
    enum Command: String, CaseIterable {
        case ping, status, apply, island, grid, settings, commandBar = "commandbar"
        case configReload = "config.reload", configWrite = "config.write", restart
    }

    /// The island moves an agent can ask for, also over `marvin://island/...`.
    enum IslandAction: String, CaseIterable {
        case open, close, toggle, sections, edit
    }

    static func encode(_ object: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Only JSON types, so a reply always encodes.
    static func sanitized(_ object: [String: Any]) -> [String: Any] {
        MarvinConfigSupport.jsonValue(object) as? [String: Any] ?? [:]
    }

    static func decode(_ text: String?) -> [String: Any]? {
        guard let data = text?.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    // MARK: Plans

    enum Plan {
        /// Printed as is; nothing else happens.
        case print(String)
        /// A partial config document to apply: through the app when it runs,
        /// straight into preferences when it does not.
        case apply([String: Any], what: String)
        /// A request only the running app can answer.
        case request(Command, [String: Any])
        case fail(String)
    }

    struct Options {
        var json = false
    }

    static func options(in arguments: inout [String]) -> Options {
        var options = Options()
        arguments.removeAll { argument in
            if argument == "--json" { options.json = true; return true }
            return false
        }
        return options
    }

    /// What `arguments` (everything after `marvin`) asks for.
    static func plan(_ arguments: [String], options: Options, defaults: UserDefaults,
                     configURL: URL) -> Plan {
        let valueFor: (String) -> Any? = { defaults.object(forKey: $0) }
        guard let first = arguments.first else { return .print(help) }
        let rest = Array(arguments.dropFirst())
        switch first {
        case "help", "-h", "--help": return .print(help)
        case "version", "--version": return .request(.ping, [:])
        case "ping": return .request(.ping, [:])
        case "status": return .request(.status, [:])
        case "describe": return .print(describe(filter: rest.first, json: options.json, valueFor: valueFor))
        case "get":
            guard let path = rest.first else { return .fail("usage: marvin get <path>") }
            return get(path, json: options.json, valueFor: valueFor)
        case "set":
            guard rest.count >= 2 else { return .fail("usage: marvin set <path> <value>") }
            return set(rest[0], rawValue: rest.dropFirst().joined(separator: " "))
        case "unset", "reset":
            guard let path = rest.first else { return .fail("usage: marvin unset <key>") }
            guard let resolved = MarvinConfigSupport.resolve(path: path), resolved.feature == nil else {
                return .fail("\(path): not a setting (features are turned on and off, not reset)")
            }
            return .apply([MarvinConfigSupport.settingsKey: [resolved.key: NSNull()]], what: "\(path) reset")
        case "feature", "features": return feature(rest, json: options.json, valueFor: valueFor)
        case "island": return island(rest)
        case "grid": return grid(rest, json: options.json, defaults: defaults)
        case "config": return config(rest, configURL: configURL, valueFor: valueFor)
        case "apply":
            guard let path = rest.first else { return .fail("usage: marvin apply <file.json>") }
            return applyFile(URL(fileURLWithPath: path))
        case "profile":
            guard rest.first == "apply" else { return .fail("usage: marvin profile apply") }
            return .apply(Defaults.marvinProfileDocument(), what: "Marvin feature profile")
        case "settings": return .request(.settings, ["page": rest.first ?? ""])
        case "commandbar", "command-bar": return .request(.commandBar, [:])
        case "restart", "relaunch": return .request(.restart, [:])
        default: return .fail("unknown command \(first); run `marvin help`")
        }
    }

    // MARK: get / set

    static func get(_ path: String, json: Bool, valueFor: (String) -> Any?) -> Plan {
        if path == "island.overview.tiles" || path == "tiles" {
            return .print(render(MarvinConfigSupport.tiles(valueFor: valueFor)) ?? "[]")
        }
        guard let resolved = MarvinConfigSupport.resolve(path: path) else {
            return .fail("\(path): unknown; run `marvin describe` for every key")
        }
        let value = valueFor(resolved.key) ?? (resolved.feature != nil ? false : NSNull())
        let shown = MarvinConfigSupport.jsonValue(value)
        if !json, let text = shown as? String { return .print(text) }
        return .print(render(shown) ?? "null")
    }

    /// `true`, `4`, `"text"`, `[1,2]` and `{...}` read as JSON; anything else
    /// is taken as a string, so `marvin set appTheme dark` just works.
    static func parseValue(_ text: String) -> Any {
        if let data = text.data(using: .utf8),
           let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            return value
        }
        switch text.lowercased() {
        case "on", "yes": return true
        case "off", "no": return false
        default: return text
        }
    }

    static func set(_ path: String, rawValue: String) -> Plan {
        if path == "island.overview.tiles" || path == "tiles" {
            return .apply(overview(["tiles": parseValue(rawValue)]), what: "tiles")
        }
        guard let resolved = MarvinConfigSupport.resolve(path: path) else {
            return .fail("\(path): unknown; run `marvin describe` for every key")
        }
        let value = parseValue(rawValue)
        if let feature = resolved.feature {
            guard let on = value as? Bool ?? (value as? NSNumber)?.boolValue else {
                return .fail("\(path): a feature is true or false")
            }
            return .apply([MarvinConfigSupport.featuresKey: [feature.rawValue: on]], what: path)
        }
        if let name = MarvinConfigSupport.overviewKeys.first(where: { $0.key == resolved.key })?.name {
            return .apply(overview([name: value]), what: path)
        }
        return .apply([MarvinConfigSupport.settingsKey: [resolved.key: value]], what: path)
    }

    static func overview(_ values: [String: Any]) -> [String: Any] {
        [MarvinConfigSupport.islandKey: [MarvinConfigSupport.overviewKey: values]]
    }

    // MARK: features

    static func feature(_ arguments: [String], json: Bool, valueFor: (String) -> Any?) -> Plan {
        guard let verb = arguments.first else { return feature(["list"], json: json, valueFor: valueFor) }
        let names = Array(arguments.dropFirst())
        switch verb {
        case "list", "ls":
            let filter = names.first
            let rows = AppFeature.allCases.filter { feature in
                let on = valueFor(feature.availabilityKey) as? Bool ?? false
                switch filter {
                case "--on", "on": return on
                case "--off", "off": return !on
                case nil: return true
                case let text?: return feature.rawValue.lowercased().contains(text.lowercased())
                    || feature.group.rawValue.lowercased().contains(text.lowercased())
                }
            }
            if json {
                return .print(render(rows.map { ["id": $0.rawValue, "group": $0.group.rawValue,
                                                 "on": valueFor($0.availabilityKey) as? Bool ?? false] }) ?? "[]")
            }
            let width = (rows.map(\.rawValue.count).max() ?? 0) + 2
            return .print(rows.map { feature in
                let on = valueFor(feature.availabilityKey) as? Bool ?? false
                return (on ? "on   " : "off  ") + feature.rawValue.padding(toLength: width, withPad: " ", startingAt: 0)
                    + feature.group.rawValue
            }.joined(separator: "\n"))
        case "on", "off", "enable", "disable":
            guard !names.isEmpty else { return .fail("usage: marvin feature \(verb) <id> [id ...]") }
            let on = verb == "on" || verb == "enable"
            var switches: [String: Any] = [:]
            for name in names {
                guard let feature = featureNamed(name) else {
                    return .fail("\(name): no such feature; run `marvin feature list`")
                }
                switches[feature.rawValue] = on
            }
            return .apply([MarvinConfigSupport.featuresKey: switches], what: "features")
        default:
            return .fail("usage: marvin feature list|on|off ...")
        }
    }

    static func featureNamed(_ name: String) -> AppFeature? {
        AppFeature(rawValue: name) ?? AppFeature.allCases.first { $0.rawValue.lowercased() == name.lowercased() }
    }

    // MARK: island

    static func island(_ arguments: [String]) -> Plan {
        guard let verb = arguments.first, let action = IslandAction(rawValue: verb) else {
            return .fail("usage: marvin island open [section]|close|toggle|sections|edit")
        }
        var args: [String: Any] = ["action": action.rawValue]
        if action == .open, let name = arguments.dropFirst().first {
            guard NotchModule(rawValue: name) != nil else {
                return .fail("\(name): no such section; one of "
                             + NotchModule.allCases.map(\.rawValue).joined(separator: ", "))
            }
            args["module"] = name
        }
        return .request(.island, args)
    }

    // MARK: grid

    static func grid(_ arguments: [String], json: Bool, defaults: UserDefaults) -> Plan {
        let valueFor: (String) -> Any? = { defaults.object(forKey: $0) }
        let verb = arguments.first ?? "show"
        let rest = Array(arguments.dropFirst())
        func number(_ name: String) -> Plan {
            guard let text = rest.first, let value = Double(text) else { return .fail("usage: marvin grid \(verb) <number>") }
            return .apply(overview([name: value.rounded() == value ? Int(value) as Any : value]), what: "grid \(verb)")
        }
        func flag(_ name: String) -> Plan {
            let value = (rest.first.map(parseValue) as? Bool) ?? true
            return .apply(overview([name: value]), what: "grid \(verb)")
        }
        func tile(_ index: Int = 0) -> NotchControlItem? {
            rest.count > index ? NotchControlItem(rawValue: rest[index]) : nil
        }
        let tileList = NotchControlItem.allCases.map(\.rawValue).joined(separator: ", ")
        // A tile list sets the order too, so one tile's change goes out as
        // the whole list with that tile edited; the rest stay where they are.
        func edit(_ item: NotchControlItem, what: String, _ change: (inout [String: Any]) -> Void) -> Plan {
            let tiles = MarvinConfigSupport.tiles(valueFor: valueFor).map { tile -> [String: Any] in
                var tile = tile
                if tile["id"] as? String == item.rawValue { change(&tile) }
                return tile
            }
            return .apply(overview(["tiles": tiles]), what: what)
        }
        switch verb {
        case "show": return .print(showGrid(json: json, defaults: defaults))
        case "on", "enable": return .apply(overview(["grid": true]), what: "grid on")
        case "off", "disable": return .apply(overview(["grid": false]), what: "grid off")
        case "columns", "cols": return number("columns")
        case "row-height", "rowheight", "height": return number("rowHeight")
        case "spacing", "gap": return number("spacing")
        case "max-rows", "maxrows": return number("maxRows")
        case "dense", "fill": return flag("dense")
        case "levels-in-row", "levels": return flag("levelsInTopRow")
        case "span", "size", "resize":
            guard let item = tile(), rest.count >= 2 else { return .fail("usage: marvin grid span <tile> <COLSxROWS|auto>; tiles: \(tileList)") }
            if rest[1] == "auto" || rest[1] == "default" {
                return edit(item, what: "\(item.rawValue) span auto") { $0["span"] = NSNull() }
            }
            guard let span = NotchOverviewSpan(rest[1]) else { return .fail("\(rest[1]): expected COLSxROWS such as 2x1") }
            return edit(item, what: "\(item.rawValue) span \(span.text)") { $0["span"] = span.text }
        case "hide", "show-tile", "unhide", "add", "remove":
            guard let item = tile() else { return .fail("usage: marvin grid \(verb) <tile>; tiles: \(tileList)") }
            let hidden = verb == "hide" || verb == "remove"
            return edit(item, what: "\(verb) \(item.rawValue)") { $0["hidden"] = hidden }
        case "move":
            guard let item = tile() else {
                return .fail("usage: marvin grid move <tile> --before <tile> | --after <tile> | --first | --last")
            }
            var order = (MarvinConfigSupport.tiles(valueFor: valueFor).compactMap { $0["id"] as? String })
                .compactMap(NotchControlItem.init(rawValue:))
            order.removeAll { $0 == item }
            switch rest.dropFirst().first {
            case "--first": order.insert(item, at: 0)
            case "--last", nil: order.append(item)
            case "--before", "--after":
                guard let target = tile(2), let index = order.firstIndex(of: target) else {
                    return .fail("move needs a tile after \(rest[1]); tiles: \(tileList)")
                }
                order.insert(item, at: rest[1] == "--before" ? index : index + 1)
            default: return .fail("usage: marvin grid move <tile> --before <tile> | --after <tile> | --first | --last")
            }
            return .apply(overview(["tiles": order.map(\.rawValue)]), what: "move \(item.rawValue)")
        case "order":
            guard !rest.isEmpty else { return .fail("usage: marvin grid order <tile> [tile ...]") }
            let ids = rest.flatMap { $0.split(separator: ",").map(String.init) }
            return .apply(overview(["tiles": ids]), what: "order")
        case "reset":
            var values: [String: Any] = [:]
            for (name, _) in MarvinConfigSupport.overviewKeys where name != "grid" { values[name] = NSNull() }
            values["tiles"] = MarvinConfigSupport.tiles(valueFor: valueFor).map { tile -> [String: Any] in
                var tile = tile
                tile["span"] = NSNull()
                return tile
            }
            return .apply(overview(values), what: "grid layout reset")
        case "edit": return .request(.island, ["action": IslandAction.edit.rawValue])
        default:
            return .fail("usage: marvin grid show|on|off|columns N|row-height N|spacing N|max-rows N|dense on|off|"
                         + "levels-in-row on|off|span <tile> CxR|hide <tile>|show-tile <tile>|move <tile> ...|order ...|reset|edit")
        }
    }

    /// The grid as an agent or a person reads it: settings, then each row
    /// with the tiles that start or continue in it.
    static func showGrid(json: Bool, defaults: UserDefaults) -> String {
        let valueFor: (String) -> Any? = { defaults.object(forKey: $0) }
        let settings = NotchOverviewGrid.settings(in: defaults)
        let shown = NotchSupport.controls(in: defaults)
        let items = NotchOverviewGrid.gridItems(controls: shown, bandLevels: 0)
        let layout = NotchOverviewGrid.layout(items: items, settings: settings)
        if json {
            return render([
                "grid": settings.enabled, "columns": settings.columns, "rowHeight": Double(settings.rowHeight),
                "spacing": Double(settings.spacing), "dense": settings.dense, "levelsInTopRow": settings.levelsInTopRow,
                "maxRows": settings.maxRows, "rows": layout.rows,
                "placements": layout.placements.map {
                    ["id": $0.item.rawValue, "column": $0.column, "row": $0.row, "span": $0.span.text] as [String: Any]
                },
                "hidden": MarvinConfigSupport.tiles(valueFor: valueFor)
                    .filter { $0["hidden"] as? Bool == true }.compactMap { $0["id"] as? String },
            ]) ?? "{}"
        }
        var lines = ["grid \(settings.enabled ? "on" : "off")  columns \(settings.columns)  row height \(Int(settings.rowHeight))"
                     + "  gap \(Int(settings.spacing))  \(settings.dense ? "dense" : "in order")"
                     + (settings.maxRows > 0 ? "  max rows \(settings.maxRows)" : "")]
        lines.append(contentsOf: asciiGrid(layout, columns: settings.columns))
        let hidden = MarvinConfigSupport.tiles(valueFor: valueFor).filter { $0["hidden"] as? Bool == true }
            .compactMap { $0["id"] as? String }
        if !hidden.isEmpty { lines.append("hidden: " + hidden.joined(separator: ", ")) }
        if !settings.enabled { lines.append("(the island shows its classic rows; `marvin grid on` uses this layout)") }
        return lines.joined(separator: "\n")
    }

    static func asciiGrid(_ layout: NotchOverviewGrid.Layout, columns: Int, cell: Int = 14) -> [String] {
        let columns = NotchOverviewGrid.clampColumns(columns)
        guard layout.rows > 0 else { return ["(no tiles)"] }
        var owner = Array(repeating: Array(repeating: -1, count: columns), count: layout.rows)
        for (index, placement) in layout.placements.enumerated() {
            for row in placement.row..<min(layout.rows, placement.row + placement.span.rows) {
                for column in placement.column..<min(columns, placement.column + placement.span.columns) {
                    owner[row][column] = index
                }
            }
        }
        let rule = "+" + Array(repeating: String(repeating: "-", count: cell) + "+", count: columns).joined()
        var lines = [rule]
        for row in 0..<layout.rows {
            var line = "|"
            var column = 0
            while column < columns {
                let index = owner[row][column]
                var width = 1
                while column + width < columns, owner[row][column + width] == index, index >= 0 { width += 1 }
                var label = ""
                if index >= 0 {
                    let placement = layout.placements[index]
                    label = placement.row == row ? " \(placement.item.rawValue) \(placement.span.text)" : "   ..."
                }
                let span = cell * width + (width - 1)
                line += String(label.prefix(span)).padding(toLength: span, withPad: " ", startingAt: 0) + "|"
                column += width
            }
            lines.append(line)
            lines.append(rule)
        }
        return lines
    }

    // MARK: config

    static func config(_ arguments: [String], configURL: URL, valueFor: (String) -> Any?) -> Plan {
        switch arguments.first ?? "path" {
        case "path": return .print(configURL.path)
        case "show":
            let document = MarvinConfigSupport.document(valueFor: valueFor)
            return .print(MarvinConfigSupport.data(for: document).flatMap { String(data: $0, encoding: .utf8) } ?? "{}")
        case "validate", "check":
            let url = arguments.dropFirst().first.map { URL(fileURLWithPath: $0) } ?? configURL
            switch readDocument(url) {
            case .failure(let message): return .fail(message)
            case .success(let document):
                let changes = MarvinConfigSupport.changes(from: document, valueFor: valueFor)
                var lines = changes.errors.map { "error: \($0)" }
                let pending = MarvinConfigSupport.summary(of: changes)
                lines.append(pending.isEmpty ? "\(url.path): valid, nothing to change"
                                             : "\(url.path): valid, would change:\n  " + pending.joined(separator: "\n  "))
                return changes.errors.isEmpty ? .print(lines.joined(separator: "\n")) : .fail(lines.joined(separator: "\n"))
            }
        case "reload": return .request(.configReload, [:])
        case "write", "save": return .request(.configWrite, [:])
        default: return .fail("usage: marvin config path|show|validate [file]|reload|write")
        }
    }

    static func applyFile(_ url: URL) -> Plan {
        switch readDocument(url) {
        case .failure(let message): return .fail(message)
        case .success(let document): return .apply(document, what: url.lastPathComponent)
        }
    }

    enum ReadResult { case success([String: Any]), failure(String) }

    static func readDocument(_ url: URL) -> ReadResult {
        guard let data = try? Data(contentsOf: url) else { return .failure("\(url.path): cannot read") }
        do {
            guard let document = try JSONSerialization.jsonObject(with: data, options: [.json5Allowed]) as? [String: Any] else {
                return .failure("\(url.path): the top level must be an object")
            }
            return .success(document)
        } catch {
            return .failure("\(url.path): not valid JSON (\((error as NSError).userInfo[NSDebugDescriptionErrorKey] ?? error.localizedDescription))")
        }
    }

    // MARK: describe

    static func describe(filter: String?, json: Bool, valueFor: (String) -> Any?) -> String {
        let features = AppFeature.allCases.map { feature -> [String: Any] in
            ["path": "features.\(feature.rawValue)", "type": "true/false", "group": feature.group.rawValue,
             "current": valueFor(feature.availabilityKey) as? Bool ?? false]
        }
        let overview = MarvinConfigSupport.overviewKeys.map { name, key -> [String: Any] in
            var row: [String: Any] = ["path": "island.overview.\(name)", "key": key,
                                      "type": Defaults.registeredDefaults[key].map(MarvinConfigSupport.typeName) ?? "value"]
            if let value = Defaults.registeredDefaults[key] { row["default"] = MarvinConfigSupport.jsonValue(value) }
            if let value = valueFor(key) { row["current"] = MarvinConfigSupport.jsonValue(value) }
            return row
        } + [["path": "island.overview.tiles", "type": "list of {id, hidden, span}",
              "ids": NotchControlItem.allCases.map(\.rawValue)]]
        let skipped = MarvinConfigSupport.islandOwnedKeys.union(MarvinConfigSupport.featureKeys().keys)
        let settings = MarvinConfigSupport.allowedKeys().subtracting(skipped).sorted().map { key -> [String: Any] in
            var row: [String: Any] = ["path": "settings.\(key)"]
            if let value = Defaults.registeredDefaults[key] {
                row["type"] = MarvinConfigSupport.typeName(value)
                row["default"] = MarvinConfigSupport.jsonValue(value)
            }
            if let value = valueFor(key) { row["current"] = MarvinConfigSupport.jsonValue(value) }
            return row
        }
        var rows = features + overview + settings
        if let filter = filter?.lowercased() {
            rows = rows.filter { ($0["path"] as? String ?? "").lowercased().contains(filter) }
        }
        if json { return render(rows) ?? "[]" }
        return rows.map { row in
            var line = row["path"] as? String ?? ""
            if let type = row["type"] as? String { line += "  (\(type))" }
            if let value = row["current"], let text = render(value) { line += "  = \(text.prefix(80))" }
            if let value = row["default"], let text = render(value) { line += "  default \(text.prefix(40))" }
            return line
        }.joined(separator: "\n")
    }

    static func render(_ value: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: value,
                                                     options: [.fragmentsAllowed, .sortedKeys, .prettyPrinted,
                                                               .withoutEscapingSlashes]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static let help = """
        marvin: drive the Marvin app from a terminal or an agent.

          marvin status                       what the running app reports (features, island, grid)
          marvin describe [filter] [--json]   every key you can get or set, with type, default and value
          marvin get <path>                   features.<id>, island.overview.<name> or a settings key
          marvin set <path> <value>           value is JSON (true, 4, "text", [..]) or a bare word
          marvin unset <key>                  back to the default
          marvin feature list [on|off|text]   feature switches
          marvin feature on|off <id> [id ...]
          marvin island open [section]|close|toggle|sections|edit
          marvin grid show [--json]           the island overview grid, drawn
          marvin grid on|off
          marvin grid columns N | row-height N | spacing N | max-rows N | dense on|off | levels-in-row on|off
          marvin grid span <tile> COLSxROWS|auto
          marvin grid move <tile> --before <tile> | --after <tile> | --first | --last
          marvin grid order <tile> [tile ...] | hide <tile> | show-tile <tile> | reset | edit
          marvin config path|show|validate [file]|reload|write
          marvin apply <file.json>            apply a partial config document
          marvin profile apply                Marvin's feature allow-list again
          marvin settings | commandbar | restart | ping

        The config file (`marvin config path`) is the same surface: edit it and
        the running app applies it within a second. Add --json for machine output.
        """
}
