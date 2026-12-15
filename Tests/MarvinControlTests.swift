// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation

/// The island's overview grid, the config file and the `marvin` command line:
/// the pure parts, so a layout or a document reads the same on every Mac.
enum MarvinControlTests {
    static func run(_ suite: TestSuite) {
        spans(suite)
        packing(suite)
        tiles(suite)
        documents(suite)
        paths(suite)
        plans(suite)
        migrations(suite)
    }

    private static func spans(_ suite: TestSuite) {
        suite.expect(NotchOverviewSpan("2x1") == NotchOverviewSpan(columns: 2, rows: 1), "a span reads as COLSxROWS")
        suite.expect(NotchOverviewSpan("3X2")?.text == "3x2", "a span ignores the case of the x")
        suite.expect(NotchOverviewSpan("x") == nil && NotchOverviewSpan("0x1") == nil && NotchOverviewSpan("2") == nil,
                     "a span needs two whole numbers above zero")
        suite.expect(NotchOverviewSpan(columns: 1, rows: 99).rows == NotchOverviewGrid.spanRowRange.upperBound,
                     "a span is never taller than the grid allows")
        let spans: [NotchControlItem: NotchOverviewSpan] = [.timer: NotchOverviewSpan(columns: 2, rows: 2),
                                                           .music: NotchOverviewSpan(columns: 4, rows: 1)]
        let text = NotchOverviewGrid.encodeSpans(spans)
        suite.expect(NotchOverviewGrid.parseSpans(text) == spans, "saved spans read back as they were written")
        suite.expect(NotchOverviewGrid.parseSpans("timer:2x1,nope:1x1,music:bad") == [.timer: NotchOverviewSpan(columns: 2, rows: 1)],
                     "an unknown tile or a broken span is skipped, not fatal")
    }

    private static func packing(_ suite: TestSuite) {
        let one = NotchOverviewSpan(columns: 1, rows: 1)
        let wide = NotchOverviewSpan(columns: 4, rows: 1)
        let tiles: [(NotchControlItem, NotchOverviewSpan)] = [(.keepAwake, one), (.music, wide), (.timer, one)]
        let sparse = NotchOverviewGrid.pack(tiles, columns: 4)
        suite.expect(sparse.placements.map { [$0.row, $0.column] } == [[0, 0], [1, 0], [2, 0]] && sparse.rows == 3,
                     "without dense packing each tile goes after the one before it")
        let dense = NotchOverviewGrid.pack(tiles, columns: 4, dense: true)
        suite.expect(dense.placements.map { [$0.row, $0.column] } == [[0, 0], [1, 0], [0, 1]] && dense.rows == 2,
                     "dense packing fills the gap a wide tile left")
        let narrow = NotchOverviewGrid.pack([(.music, NotchOverviewSpan(columns: 6, rows: 1))], columns: 3)
        suite.expect(narrow.placements.first?.span.columns == 3, "a tile wider than the grid is cut to the grid")
        let tall = NotchOverviewGrid.pack([(.timer, NotchOverviewSpan(columns: 1, rows: 2)), (.calendar, one), (.mixer, one)],
                                          columns: 2)
        suite.expect(tall.placements.map { [$0.row, $0.column] } == [[0, 0], [0, 1], [1, 1]] && tall.rows == 2,
                     "a two-row tile keeps its cells free of the tiles after it")

        var settings = NotchOverviewGrid.Settings()
        settings.columns = 4
        let layout = NotchOverviewGrid.layout(items: [.music, .timer, .calendar, .keepAwake], settings: settings)
        suite.expect(layout.placements.map(\.span.text) == ["4x2", "2x1", "2x1", "1x1"] && layout.rows == 3,
                     "the first layout gives the player the full width and two rows")
        settings.spans = [.music: NotchOverviewSpan(columns: 2, rows: 1)]
        let custom = NotchOverviewGrid.layout(items: [.music, .timer], settings: settings)
        suite.expect(custom.placements.map { [$0.row, $0.column] } == [[0, 0], [0, 2]] && custom.rows == 1,
                     "a chosen span replaces the default one")
    }

    private static func tiles(_ suite: TestSuite) {
        let store: [String: Any] = [DefaultsKey.notchControlOrder: "",
                                    DefaultsKey.notchHiddenControls: "screenshot",
                                    DefaultsKey.notchOverviewSpans: "calendar:1x1"]
        let valueFor: (String) -> Any? = { store[$0] }
        let listed = MarvinConfigSupport.tiles(valueFor: valueFor)
        suite.expect(listed.count == NotchControlItem.allCases.count, "the tile list names every control")
        suite.expect(listed.first(where: { $0["id"] as? String == "screenshot" })?["hidden"] as? Bool == true,
                     "the tile list says which tiles are hidden")
        suite.expect(listed.first(where: { $0["id"] as? String == "calendar" })?["span"] as? String == "1x1",
                     "the tile list carries a chosen span")

        let input: [Any] = ["timer", ["id": "music", "span": "4x1", "hidden": true] as [String: Any],
                            ["id": "calendar", "span": "auto"] as [String: Any],
                            ["id": "screenshot", "hidden": false] as [String: Any]]
        if case .success(let values) = MarvinConfigSupport.tileSettings(input, valueFor: valueFor) {
            let order = (values[DefaultsKey.notchControlOrder] as? String ?? "").split(separator: ",").map(String.init)
            suite.expect(Array(order.prefix(4)) == ["timer", "music", "calendar", "screenshot"]
                         && order.count == NotchControlItem.allCases.count,
                         "listed tiles go first in their order and the rest keep theirs after them")
            suite.expect(values[DefaultsKey.notchOverviewSpans] as? String == "music:4x1",
                         "a tile's span is saved and \"auto\" drops the chosen one")
            let hidden = (values[DefaultsKey.notchHiddenControls] as? String ?? "").split(separator: ",").map(String.init)
            suite.expect(hidden == ["music"], "a tile list hides and shows tiles")
        } else {
            suite.expect(false, "a valid tile list is accepted")
        }
        for (bad, label) in [(["timer", "timer"] as [Any], "a tile listed twice"),
                             (["nope"] as [Any], "an unknown tile"),
                             ([["id": "timer", "span": "wide"] as [String: Any]] as [Any], "a broken span")] {
            if case .success = MarvinConfigSupport.tileSettings(bad, valueFor: valueFor) {
                suite.expect(false, "\(label) is refused")
            }
        }
    }

    private static func documents(_ suite: TestSuite) {
        let feature = AppFeature.commandBar
        let store: [String: Any] = [feature.availabilityKey: false, DefaultsKey.notchOverviewColumns: 4,
                                    DefaultsKey.notchOverviewRowHeight: 64.0]
        let valueFor: (String) -> Any? = { store[$0] }

        let turnOn = MarvinConfigSupport.changes(from: ["features": [feature.rawValue: true]], valueFor: valueFor)
        suite.expect(turnOn.features == [feature: true] && turnOn.errors.isEmpty, "a document turns a feature on")
        let same = MarvinConfigSupport.changes(from: ["features": [feature.rawValue: false],
                                                      "island": ["overview": ["columns": 4]]], valueFor: valueFor)
        suite.expect(same.isEmpty && same.errors.isEmpty, "values that match the preferences change nothing")
        let wrongFeature = MarvinConfigSupport.changes(from: ["features": [feature.rawValue: "yes", "nope": true] as [String: Any]],
                                                       valueFor: valueFor)
        suite.expect(wrongFeature.isEmpty && wrongFeature.errors.count == 2,
                     "a feature needs a real true or false and a known name")

        let grid = MarvinConfigSupport.changes(from: ["island": ["overview": ["columns": 6, "rowHeight": 80]]],
                                               valueFor: valueFor)
        suite.expect(grid.settings[DefaultsKey.notchOverviewColumns] as? Int == 6
                     && grid.settings[DefaultsKey.notchOverviewRowHeight] as? Double == 80,
                     "overview numbers keep the type of the preference they set")
        let fraction = MarvinConfigSupport.changes(from: ["island": ["overview": ["columns": 6.5, "colour": 1] as [String: Any]]],
                                                   valueFor: valueFor)
        suite.expect(fraction.isEmpty && fraction.errors.count == 2,
                     "a fraction where a whole number belongs, or an unknown name, is reported and skipped")
        let misplaced = MarvinConfigSupport.changes(from: ["settings": [feature.availabilityKey: true,
                                                                        "noSuchSettingAnywhere": 1] as [String: Any]],
                                                    valueFor: valueFor)
        suite.expect(misplaced.isEmpty && misplaced.errors.count == 2,
                     "settings refuse feature switches and keys this build does not export")
        let reset = MarvinConfigSupport.changes(from: ["settings": [DefaultsKey.notchOverviewColumns: NSNull()]],
                                                valueFor: valueFor)
        suite.expect(reset.settings[DefaultsKey.notchOverviewColumns] is NSNull, "null resets a setting")
        let omitted = MarvinConfigSupport.changes(
            from: ["settings": [DefaultsKey.notchOverviewColumns: [MarvinConfigSupport.omittedKey: 123]]],
            valueFor: valueFor)
        suite.expect(omitted.isEmpty && omitted.errors.isEmpty, "an omitted value stays as it is")
        let newer = MarvinConfigSupport.changes(from: ["marvin": MarvinConfigSupport.formatVersion + 1,
                                                       "features": [feature.rawValue: true]], valueFor: valueFor)
        suite.expect(newer.isEmpty && newer.errors.count == 1, "a newer file format is not half applied")
        suite.expect(MarvinConfigSupport.changes(from: ["partial": true], valueFor: valueFor).partial,
                     "a partial file says so")

        let document = MarvinConfigSupport.document(valueFor: valueFor)
        suite.expect((document["features"] as? [String: Any])?.count == AppFeature.allCases.count,
                     "the document lists every feature")
        suite.expect(MarvinConfigSupport.data(for: document) != nil, "the document is valid JSON")
        let back = MarvinConfigSupport.changes(from: document, valueFor: valueFor)
        suite.expect(back.features.isEmpty && back.errors.isEmpty,
                     "a document read straight back changes no feature and reports nothing")

        let merged = MarvinConfigSupport.merge(["island": ["overview": ["columns": 4, "dense": false] as [String: Any]], "list": [1, 2]],
                                               ["island": ["overview": ["columns": 6]], "list": [3]])
        let overview = (merged["island"] as? [String: Any])?["overview"] as? [String: Any]
        suite.expect(overview?["columns"] as? Int == 6 && overview?["dense"] as? Bool == false
                     && merged["list"] as? [Int] == [3],
                     "a patch merges objects key by key and replaces lists")

        suite.expect(MarvinConfigSupport.jsonValue(Data("{\"a\":1}".utf8)) is [String: Any]
                     && (MarvinConfigSupport.jsonValue(Data([0, 1, 2])) as? [String: Any])?["$data"] != nil,
                     "data reads as its JSON when it holds some, else as base64")
        let roundTrip = MarvinConfigSupport.preferenceValue(MarvinConfigSupport.jsonValue(Data([0, 1, 2])), key: "")
        suite.expect(roundTrip as? Data == Data([0, 1, 2]), "base64 data reads back as the same bytes")
    }

    private static func paths(_ suite: TestSuite) {
        let home = URL(fileURLWithPath: "/Users/test", isDirectory: true)
        suite.expect(MarvinConfigSupport.directory(environment: [:], home: home, isDeveloperBuild: false).path
                     == "/Users/test/.config/marvin", "the config lives in ~/.config/marvin")
        suite.expect(MarvinConfigSupport.directory(environment: [:], home: home, isDeveloperBuild: true).path
                     == "/Users/test/.config/marvin-dev", "the Developer build keeps a folder of its own")
        suite.expect(MarvinConfigSupport.directory(environment: ["XDG_CONFIG_HOME": "/tmp/xdg"], home: home,
                                                   isDeveloperBuild: false).path == "/tmp/xdg/marvin",
                     "XDG_CONFIG_HOME moves the folder")
        suite.expect(MarvinConfigSupport.directory(environment: ["MARVIN_CONFIG_DIR": "/tmp/m", "XDG_CONFIG_HOME": "/x"],
                                                   home: home, isDeveloperBuild: false).path == "/tmp/m",
                     "MARVIN_CONFIG_DIR names the folder outright")
        suite.expect(MarvinConfigSupport.directory(environment: ["MARVIN_CONFIG_DIR": "relative"], home: home,
                                                   isDeveloperBuild: false).path == "/Users/test/.config/marvin",
                     "a relative MARVIN_CONFIG_DIR is ignored")

        suite.expect(MarvinConfigSupport.resolve(path: "features.commandBar")?.feature == .commandBar,
                     "features.<id> names a feature")
        suite.expect(MarvinConfigSupport.resolve(path: "commandBar")?.feature == .commandBar,
                     "a bare feature id names the feature")
        suite.expect(MarvinConfigSupport.resolve(path: "island.overview.columns")?.key == DefaultsKey.notchOverviewColumns,
                     "island.overview.<name> names the grid preference")
        suite.expect(MarvinConfigSupport.resolve(path: "settings.\(DefaultsKey.notchOverviewColumns)")?.key
                     == DefaultsKey.notchOverviewColumns, "settings.<key> names the setting")
        suite.expect(MarvinConfigSupport.resolve(path: "noSuchSettingAnywhere") == nil, "an unknown path resolves to nothing")

        suite.expect(MarvinControlSupport.parseValue("true") as? Bool == true
                     && MarvinControlSupport.parseValue("off") as? Bool == false
                     && MarvinControlSupport.parseValue("4") as? Int == 4
                     && MarvinControlSupport.parseValue("dark") as? String == "dark"
                     && (MarvinControlSupport.parseValue("[1,2]") as? [Any])?.count == 2,
                     "command line values read as JSON first, then on/off, then text")
        var arguments = ["grid", "--json", "show"]
        let options = MarvinControlSupport.options(in: &arguments)
        suite.expect(options.json && arguments == ["grid", "show"], "--json is taken out wherever it stands")
        let request = ["id": "1", "command": "ping", "args": ["date": Date(timeIntervalSince1970: 0)]] as [String: Any]
        let text = MarvinControlSupport.encode(MarvinControlSupport.sanitized(request))
        suite.expect(MarvinControlSupport.decode(text)?["command"] as? String == "ping",
                     "a request survives the trip through the notification as JSON")
    }

    private static func plans(_ suite: TestSuite) {
        let domain = "com.vorssaint.tests.marvin-control." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set("timer,music,calendar", forKey: DefaultsKey.notchControlOrder)
        defaults.set("screenshot", forKey: DefaultsKey.notchHiddenControls)
        let config = URL(fileURLWithPath: "/tmp/marvin-tests/config.json")
        func plan(_ words: [String]) -> MarvinControlSupport.Plan {
            MarvinControlSupport.plan(words, options: .init(), defaults: defaults, configURL: config)
        }
        func overview(_ plan: MarvinControlSupport.Plan) -> [String: Any]? {
            guard case .apply(let document, _) = plan else { return nil }
            return (document["island"] as? [String: Any])?["overview"] as? [String: Any]
        }
        func ids(_ overview: [String: Any]?) -> [String] {
            (overview?["tiles"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        }

        suite.expect(overview(plan(["grid", "columns", "6"]))?["columns"] as? Int == 6, "marvin grid columns 6")
        suite.expect(overview(plan(["grid", "row-height", "72.5"]))?["rowHeight"] as? Double == 72.5,
                     "marvin grid row-height keeps a fraction")
        suite.expect(overview(plan(["grid", "dense", "off"]))?["dense"] as? Bool == false, "marvin grid dense off")
        suite.expect(overview(plan(["grid", "on"]))?["grid"] as? Bool == true, "marvin grid on")

        let span = overview(plan(["grid", "span", "music", "2x1"]))
        suite.expect(Array(ids(span).prefix(3)) == ["timer", "music", "calendar"],
                     "resizing a tile leaves the order as it was")
        suite.expect((span?["tiles"] as? [[String: Any]])?.first { $0["id"] as? String == "music" }?["span"] as? String == "2x1",
                     "marvin grid span sets the tile's span")
        let hide = overview(plan(["grid", "hide", "calendar"]))
        suite.expect(Array(ids(hide).prefix(3)) == ["timer", "music", "calendar"]
                     && (hide?["tiles"] as? [[String: Any]])?.first { $0["id"] as? String == "calendar" }?["hidden"] as? Bool == true,
                     "hiding a tile leaves the order as it was")
        suite.expect(Array(ids(overview(plan(["grid", "move", "calendar", "--first"]))).prefix(3)) == ["calendar", "timer", "music"],
                     "marvin grid move --first")
        suite.expect(Array(ids(overview(plan(["grid", "move", "timer", "--after", "calendar"]))).prefix(3)) == ["music", "calendar", "timer"],
                     "marvin grid move --after")
        let reset = overview(plan(["grid", "reset"]))
        suite.expect(Array(ids(reset).prefix(3)) == ["timer", "music", "calendar"] && reset?["columns"] is NSNull,
                     "marvin grid reset clears sizes and keeps the order")

        if case .apply(let document, _) = plan(["set", "features.commandBar", "on"]) {
            suite.expect((document["features"] as? [String: Any])?["commandBar"] as? Bool == true,
                         "marvin set features.commandBar on")
        } else { suite.expect(false, "marvin set features.commandBar on plans a change") }
        if case .request(let command, let args) = plan(["island", "open", "music"]) {
            suite.expect(command == .island && args["module"] as? String == "music", "marvin island open music")
        } else { suite.expect(false, "marvin island open music asks the app") }
        for words in [["frobnicate"], ["island", "open", "nowhere"], ["grid", "span", "music", "wide"],
                      ["grid", "columns"], ["set", "noSuchSettingAnywhere", "1"], ["unset", "features.commandBar"]] {
            if case .fail = plan(words) { continue }
            suite.expect(false, "marvin \(words.joined(separator: " ")) is refused")
        }
        if case .print(let text) = plan([]) {
            suite.expect(text.contains("marvin grid"), "marvin with no words prints the help")
        }
    }

    private static func migrations(_ suite: TestSuite) {
        let domain = "com.vorssaint.tests.marvin-grid." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(false, forKey: DefaultsKey.notchOverviewGrid)
        defaults.set(false, forKey: DefaultsKey.hasOnboarded)
        Defaults.turnOnOverviewGridOnce(in: defaults)
        suite.expect(!defaults.bool(forKey: DefaultsKey.notchOverviewGrid),
                     "the grid waits until onboarding is done")
        defaults.set(true, forKey: DefaultsKey.hasOnboarded)
        Defaults.turnOnOverviewGridOnce(in: defaults)
        suite.expect(defaults.bool(forKey: DefaultsKey.notchOverviewGrid), "an onboarded Marvin gets the grid once")
        defaults.set(false, forKey: DefaultsKey.notchOverviewGrid)
        Defaults.turnOnOverviewGridOnce(in: defaults)
        suite.expect(!defaults.bool(forKey: DefaultsKey.notchOverviewGrid), "turning the grid off sticks")

        let profile = Defaults.marvinProfileDocument()
        let features = profile["features"] as? [String: Any] ?? [:]
        suite.expect(features.count == AppFeature.allCases.count, "the profile names every feature")
        suite.expect(AppFeature.allCases.allSatisfy { (features[$0.rawValue] as? Bool) == Defaults.marvinProfileOn.contains($0) },
                     "the profile turns on exactly the allow-list")

        let scopeDomain = "com.vorssaint.tests.marvin-file-scopes." + UUID().uuidString
        let scopeDefaults = UserDefaults(suiteName: scopeDomain)!
        defer { scopeDefaults.removePersistentDomain(forName: scopeDomain) }
        scopeDefaults.register(defaults: Defaults.registeredDefaults)
        scopeDefaults.set(false, forKey: DefaultsKey.hasOnboarded)
        Defaults.seedMarvinFileScopesOnce(in: scopeDefaults, domainName: scopeDomain)
        suite.expect(scopeDefaults.persistentDomain(forName: scopeDomain)?[DefaultsKey.commandBarFileScopes] == nil,
                     "file scopes wait until onboarding is done")
        scopeDefaults.set(true, forKey: DefaultsKey.hasOnboarded)
        Defaults.seedMarvinFileScopesOnce(in: scopeDefaults, domainName: scopeDomain)
        suite.expect(scopeDefaults.string(forKey: DefaultsKey.commandBarFileScopes) == "~",
                     "an onboarded Marvin seeds the home folder once even when registered defaults are present")
        scopeDefaults.set("", forKey: DefaultsKey.commandBarFileScopes)
        Defaults.seedMarvinFileScopesOnce(in: scopeDefaults, domainName: scopeDomain)
        suite.expect(scopeDefaults.string(forKey: DefaultsKey.commandBarFileScopes) == "",
                     "clearing file scopes afterwards sticks")

        let presetDomain = "com.vorssaint.tests.marvin-file-scopes-preset." + UUID().uuidString
        let presetDefaults = UserDefaults(suiteName: presetDomain)!
        defer { presetDefaults.removePersistentDomain(forName: presetDomain) }
        presetDefaults.register(defaults: Defaults.registeredDefaults)
        presetDefaults.set(true, forKey: DefaultsKey.hasOnboarded)
        presetDefaults.set("", forKey: DefaultsKey.commandBarFileScopes)
        Defaults.seedMarvinFileScopesOnce(in: presetDefaults, domainName: presetDomain)
        suite.expect(presetDefaults.string(forKey: DefaultsKey.commandBarFileScopes) == "",
                     "a saved empty file scope list is never overwritten")
    }
}
