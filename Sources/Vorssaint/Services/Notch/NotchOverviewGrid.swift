// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import CoreGraphics
import Foundation

/// How many grid cells a home page tile covers.
struct NotchOverviewSpan: Equatable, Hashable {
    var columns: Int
    var rows: Int

    init(columns: Int, rows: Int) {
        self.columns = max(1, columns)
        self.rows = min(NotchOverviewGrid.spanRowRange.upperBound, max(1, rows))
    }

    /// "4x2" for four columns and two rows.
    init?(_ text: String) {
        let parts = text.lowercased().split(separator: "x")
        guard parts.count == 2, let columns = Int(parts[0]), let rows = Int(parts[1]),
              columns > 0, rows > 0 else { return nil }
        self.init(columns: columns, rows: rows)
    }

    var text: String { "\(columns)x\(rows)" }
}

/// The island's home page ("overview") as a grid the person lays out: how
/// many columns, how tall a row is, the gap between cells, and how many
/// cells each tile covers. Order and visibility are the controls' own order
/// and hidden list, so Settings, the island's edit mode, the config file and
/// the command line all edit one layout.
///
/// Pure logic over UserDefaults, so the tests can pin the packing down.
enum NotchOverviewGrid {
    static let columnRange = 1...8
    static let spanRowRange = 1...6
    static let rowHeightRange: ClosedRange<Double> = 28...160
    static let spacingRange: ClosedRange<Double> = 0...24
    static let maxRowsRange = 0...12
    static let defaultColumns = 4
    static let defaultRowHeight = 64.0
    static let defaultSpacing = 8.0

    struct Settings: Equatable {
        var enabled = false
        var columns = NotchOverviewGrid.defaultColumns
        var rowHeight = CGFloat(NotchOverviewGrid.defaultRowHeight)
        var spacing = CGFloat(NotchOverviewGrid.defaultSpacing)
        /// Fill gaps a wide tile left with later small ones.
        var dense = false
        /// Volume and brightness keep their place beside the camera; off,
        /// they become tiles like the rest.
        var levelsInTopRow = true
        /// Rows the island shows before the grid scrolls; 0 shows them all.
        var maxRows = 0
        var spans: [NotchControlItem: NotchOverviewSpan] = [:]
    }

    struct Placement: Equatable {
        let item: NotchControlItem
        let column: Int
        let row: Int
        let span: NotchOverviewSpan
    }

    struct Layout: Equatable {
        var placements: [Placement] = []
        var rows = 0
    }

    // MARK: Reading

    static func settings(in defaults: UserDefaults = .standard) -> Settings {
        var result = Settings()
        result.enabled = defaults.bool(forKey: DefaultsKey.notchOverviewGrid)
        if defaults.object(forKey: DefaultsKey.notchOverviewColumns) != nil {
            result.columns = clampColumns(defaults.integer(forKey: DefaultsKey.notchOverviewColumns))
        }
        if defaults.object(forKey: DefaultsKey.notchOverviewRowHeight) != nil {
            result.rowHeight = CGFloat(clamp(defaults.double(forKey: DefaultsKey.notchOverviewRowHeight),
                                             to: rowHeightRange, fallback: defaultRowHeight))
        }
        if defaults.object(forKey: DefaultsKey.notchOverviewSpacing) != nil {
            result.spacing = CGFloat(clamp(defaults.double(forKey: DefaultsKey.notchOverviewSpacing),
                                           to: spacingRange, fallback: defaultSpacing))
        }
        result.dense = defaults.bool(forKey: DefaultsKey.notchOverviewDense)
        if defaults.object(forKey: DefaultsKey.notchOverviewLevelsInTopRow) != nil {
            result.levelsInTopRow = defaults.bool(forKey: DefaultsKey.notchOverviewLevelsInTopRow)
        }
        result.maxRows = min(maxRowsRange.upperBound, max(0, defaults.integer(forKey: DefaultsKey.notchOverviewMaxRows)))
        result.spans = parseSpans(defaults.string(forKey: DefaultsKey.notchOverviewSpans) ?? "")
        return result
    }

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: DefaultsKey.notchOverviewGrid)
    }

    /// The grid moves the levels out of the top row only when asked to.
    static func takesLevelsFromTopRow(in defaults: UserDefaults = .standard) -> Bool {
        isEnabled(in: defaults) && !settings(in: defaults).levelsInTopRow
    }

    static func clampColumns(_ value: Int) -> Int {
        min(columnRange.upperBound, max(columnRange.lowerBound, value))
    }

    static func clamp(_ value: Double, to range: ClosedRange<Double>, fallback: Double) -> Double {
        value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
    }

    /// A first layout that reads well at four columns: the player across the
    /// grid, levels and the two live tiles two cells wide, the rest one.
    static func defaultSpan(for item: NotchControlItem, columns: Int) -> NotchOverviewSpan {
        switch item {
        case .music: return NotchOverviewSpan(columns: columns, rows: 2)
        case .volume, .brightness, .keyboardLight, .timer, .calendar:
            return NotchOverviewSpan(columns: min(columns, 2), rows: 1)
        default: return NotchOverviewSpan(columns: 1, rows: 1)
        }
    }

    /// The saved span, or the default, never wider than the grid.
    static func span(for item: NotchControlItem, in settings: Settings) -> NotchOverviewSpan {
        let span = settings.spans[item] ?? defaultSpan(for: item, columns: settings.columns)
        return NotchOverviewSpan(columns: min(span.columns, settings.columns), rows: span.rows)
    }

    static func parseSpans(_ text: String) -> [NotchControlItem: NotchOverviewSpan] {
        var result: [NotchControlItem: NotchOverviewSpan] = [:]
        for entry in text.split(separator: ",") {
            let pair = entry.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2, let item = NotchControlItem(rawValue: pair[0]),
                  let span = NotchOverviewSpan(pair[1]) else { continue }
            result[item] = span
        }
        return result
    }

    static func encodeSpans(_ spans: [NotchControlItem: NotchOverviewSpan]) -> String {
        NotchControlItem.allCases.compactMap { item in spans[item].map { "\(item.rawValue):\($0.text)" } }
            .joined(separator: ",")
    }

    // MARK: Layout

    /// The tiles the grid shows, in order: every shown control but the
    /// levels the top row holds.
    static func gridItems(controls: [NotchControlItem], bandLevels: Int) -> [NotchControlItem] {
        var skipped = 0
        return controls.filter { item in
            guard item.isLevel, skipped < bandLevels else { return true }
            skipped += 1
            return false
        }
    }

    /// Places tiles row by row, as CSS grid's auto placement does: each one
    /// at the first free cells after the one before it, or, dense, at the
    /// first free cells anywhere.
    static func pack(_ tiles: [(NotchControlItem, NotchOverviewSpan)], columns: Int, dense: Bool = false) -> Layout {
        let columns = clampColumns(columns)
        var taken: [[Bool]] = []
        var layout = Layout()
        var cursor = 0
        func free(_ row: Int, _ column: Int, _ span: NotchOverviewSpan) -> Bool {
            guard column + span.columns <= columns else { return false }
            for r in row..<(row + span.rows) where r < taken.count {
                for c in column..<(column + span.columns) where taken[r][c] { return false }
            }
            return true
        }
        for (item, requested) in tiles {
            let span = NotchOverviewSpan(columns: min(requested.columns, columns), rows: requested.rows)
            var position = dense ? 0 : cursor
            while !free(position / columns, position % columns, span) { position += 1 }
            let row = position / columns, column = position % columns
            while taken.count < row + span.rows { taken.append(Array(repeating: false, count: columns)) }
            for r in row..<(row + span.rows) {
                for c in column..<(column + span.columns) { taken[r][c] = true }
            }
            layout.placements.append(Placement(item: item, column: column, row: row, span: span))
            layout.rows = max(layout.rows, row + span.rows)
            cursor = position
        }
        return layout
    }

    static func layout(items: [NotchControlItem], settings: Settings) -> Layout {
        pack(items.map { ($0, span(for: $0, in: settings)) }, columns: settings.columns, dense: settings.dense)
    }

    static func height(rows: Int, settings: Settings) -> CGFloat {
        guard rows > 0 else { return 0 }
        return CGFloat(rows) * settings.rowHeight + CGFloat(rows - 1) * settings.spacing
    }

    /// The page's height: every row, or the first `maxRows` while the rest scroll.
    static func visibleHeight(rows: Int, settings: Settings) -> CGFloat {
        height(rows: settings.maxRows > 0 ? min(rows, settings.maxRows) : rows, settings: settings)
    }

    static func cellWidth(width: CGFloat, settings: Settings) -> CGFloat {
        let columns = CGFloat(clampColumns(settings.columns))
        return max(0, (width - (columns - 1) * settings.spacing) / columns)
    }

    static func frame(of placement: Placement, width: CGFloat, settings: Settings) -> CGRect {
        let cell = cellWidth(width: width, settings: settings)
        return CGRect(x: CGFloat(placement.column) * (cell + settings.spacing),
                      y: CGFloat(placement.row) * (settings.rowHeight + settings.spacing),
                      width: CGFloat(placement.span.columns) * cell + CGFloat(placement.span.columns - 1) * settings.spacing,
                      height: CGFloat(placement.span.rows) * settings.rowHeight + CGFloat(placement.span.rows - 1) * settings.spacing)
    }

    /// The home page's height while the grid is on; nil while it is off.
    static func pageHeight(controls: [NotchControlItem], bandLevels: Int,
                           in defaults: UserDefaults = .standard) -> CGFloat? {
        let settings = settings(in: defaults)
        guard settings.enabled else { return nil }
        let items = gridItems(controls: controls, bandLevels: settings.levelsInTopRow ? bandLevels : 0)
        guard !items.isEmpty else { return nil }
        return visibleHeight(rows: layout(items: items, settings: settings).rows, settings: settings)
    }

    /// Every row, for the page to scroll through.
    static func contentHeight(controls: [NotchControlItem], bandLevels: Int,
                              in defaults: UserDefaults = .standard) -> CGFloat? {
        let settings = settings(in: defaults)
        guard settings.enabled else { return nil }
        let items = gridItems(controls: controls, bandLevels: settings.levelsInTopRow ? bandLevels : 0)
        guard !items.isEmpty else { return nil }
        return height(rows: layout(items: items, settings: settings).rows, settings: settings)
    }

    // MARK: Editing

    static func setSpan(_ span: NotchOverviewSpan?, for item: NotchControlItem, in defaults: UserDefaults = .standard) {
        var spans = parseSpans(defaults.string(forKey: DefaultsKey.notchOverviewSpans) ?? "")
        spans[item] = span
        defaults.set(encodeSpans(spans), forKey: DefaultsKey.notchOverviewSpans)
    }

    /// The full order, saved, with `item` moved to `index` among the shown
    /// controls. Hidden ones keep their place relative to the rest.
    static func move(_ item: NotchControlItem, before target: NotchControlItem?, in defaults: UserDefaults = .standard) {
        guard item != target else { return }
        let stored = (defaults.string(forKey: DefaultsKey.notchControlOrder) ?? "")
            .split(separator: ",").compactMap { NotchControlItem(rawValue: String($0)) }
        var seen = Set<NotchControlItem>()
        var order = (stored + NotchControlItem.allCases).filter { seen.insert($0).inserted }
        order.removeAll { $0 == item }
        if let target, let index = order.firstIndex(of: target) {
            order.insert(item, at: index)
        } else {
            order.append(item)
        }
        defaults.set(order.map(\.rawValue).joined(separator: ","), forKey: DefaultsKey.notchControlOrder)
    }

    static func setHidden(_ item: NotchControlItem, _ hidden: Bool, in defaults: UserDefaults = .standard) {
        var list = (defaults.string(forKey: DefaultsKey.notchHiddenControls) ?? NotchControlItem.defaultHidden)
            .split(separator: ",").map(String.init).filter { !$0.isEmpty }
        list.removeAll { $0 == item.rawValue }
        if hidden { list.append(item.rawValue) }
        defaults.set(list.joined(separator: ","), forKey: DefaultsKey.notchHiddenControls)
    }

    static func isHidden(_ item: NotchControlItem, in defaults: UserDefaults = .standard) -> Bool {
        (defaults.string(forKey: DefaultsKey.notchHiddenControls) ?? NotchControlItem.defaultHidden)
            .split(separator: ",").contains { $0 == item.rawValue }
    }

    /// Back to the default spans and sizes; order and visibility stay.
    static func resetLayout(in defaults: UserDefaults = .standard) {
        for key in [DefaultsKey.notchOverviewSpans, DefaultsKey.notchOverviewColumns, DefaultsKey.notchOverviewRowHeight,
                    DefaultsKey.notchOverviewSpacing, DefaultsKey.notchOverviewDense, DefaultsKey.notchOverviewMaxRows] {
            defaults.removeObject(forKey: key)
        }
    }
}
