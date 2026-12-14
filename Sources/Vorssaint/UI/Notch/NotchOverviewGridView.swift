// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import SwiftUI

private struct NotchGridTileKey: EnvironmentKey {
    static let defaultValue: CGSize? = nil
}

extension EnvironmentValues {
    /// The cell a home grid gives a tile. Tiles that read it fill the cell
    /// and pick a layout for its shape; nil draws them at their rail size.
    var notchGridTile: CGSize? {
        get { self[NotchGridTileKey.self] }
        set { self[NotchGridTileKey.self] = newValue }
    }
}

/// Whether the home grid is being edited. Shared so the command line, the
/// URL scheme and the grid's own menu all switch the same mode.
final class NotchOverviewEditor: ObservableObject {
    static let shared = NotchOverviewEditor()
    @Published var editing = false
    private init() {}
}

/// The island's home page as a grid. Every tile is a control the person
/// chose; edit mode drags tiles to reorder them, drags a corner to resize
/// them, hides them and brings hidden ones back. The layout lives in
/// UserDefaults, so the config file and the command line edit the same one.
struct NotchOverviewGridView<Tile: View>: View {
    @ObservedObject var service: NotchService
    let width: CGFloat
    let items: [NotchControlItem]
    @ViewBuilder let tile: (NotchControlItem, CGSize) -> Tile

    @ObservedObject private var editor = NotchOverviewEditor.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // Read so any change, from here, Settings, the file or the command line,
    // lays the grid out again.
    @AppStorage(DefaultsKey.notchOverviewColumns) private var columns = NotchOverviewGrid.defaultColumns
    @AppStorage(DefaultsKey.notchOverviewRowHeight) private var rowHeight = NotchOverviewGrid.defaultRowHeight
    @AppStorage(DefaultsKey.notchOverviewSpacing) private var spacing = NotchOverviewGrid.defaultSpacing
    @AppStorage(DefaultsKey.notchOverviewSpans) private var spans = ""
    @AppStorage(DefaultsKey.notchOverviewDense) private var dense = false
    @AppStorage(DefaultsKey.notchHiddenControls) private var hidden = NotchControlItem.defaultHidden

    @State private var dragging: NotchControlItem?
    @State private var dragOffset: CGSize = .zero
    @State private var resizing: NotchControlItem?
    @State private var resizeSpan: NotchOverviewSpan?

    private var settings: NotchOverviewGrid.Settings {
        var result = NotchOverviewGrid.settings()
        if let resizing, let resizeSpan { result.spans[resizing] = resizeSpan }
        return result
    }

    var body: some View {
        let settings = self.settings
        let layout = NotchOverviewGrid.layout(items: items, settings: settings)
        let height = NotchOverviewGrid.height(rows: layout.rows, settings: settings)
        ZStack(alignment: .topLeading) {
            if editor.editing {
                cells(rows: layout.rows, settings: settings)
            }
            ForEach(layout.placements, id: \.item) { placement in
                let frame = NotchOverviewGrid.frame(of: placement, width: width, settings: settings)
                cell(placement, frame: frame, layout: layout, settings: settings)
                    .frame(width: frame.width, height: frame.height)
                    .offset(x: frame.minX + (dragging == placement.item ? dragOffset.width : 0),
                            y: frame.minY + (dragging == placement.item ? dragOffset.height : 0))
                    .zIndex(dragging == placement.item || resizing == placement.item ? 2 : 0)
            }
        }
        .frame(width: width, height: max(height, editor.editing ? settings.rowHeight : 0), alignment: .topLeading)
        .animation(reduceMotion || dragging != nil ? nil : .spring(duration: 0.28, bounce: 0.12), value: layout)
        .overlay(alignment: .bottom) {
            if editor.editing { toolbar.padding(.bottom, 4) }
        }
        .contextMenu {
            Button(editor.editing ? "Done Editing" : "Edit Layout") { editor.editing.toggle() }
            Menu("Columns") {
                ForEach(Array(NotchOverviewGrid.columnRange), id: \.self) { count in
                    Button("\(count)\(count == settings.columns ? " ✓" : "")") { columns = count }
                }
            }
            Button("Reset Layout") { NotchOverviewGrid.resetLayout() }
        }
        .onDisappear { editor.editing = false }
    }

    /// The empty cells, drawn while editing so a drop or a resize has
    /// something to land on.
    private func cells(rows: Int, settings: NotchOverviewGrid.Settings) -> some View {
        let shown = max(1, rows)
        let cell = NotchOverviewGrid.cellWidth(width: width, settings: settings)
        return ForEach(0..<(shown * settings.columns), id: \.self) { index in
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.white.opacity(0.08), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                .frame(width: cell, height: settings.rowHeight)
                .offset(x: CGFloat(index % settings.columns) * (cell + settings.spacing),
                        y: CGFloat(index / settings.columns) * (settings.rowHeight + settings.spacing))
        }
    }

    @ViewBuilder
    private func cell(_ placement: NotchOverviewGrid.Placement, frame: CGRect,
                      layout: NotchOverviewGrid.Layout, settings: NotchOverviewGrid.Settings) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        tile(placement.item, frame.size)
            .environment(\.notchGridTile, frame.size)
            .frame(width: frame.width, height: frame.height)
            .allowsHitTesting(!editor.editing)
            .overlay {
                if editor.editing {
                    shape.strokeBorder(NotchDesign.Accent.violet.opacity(dragging == placement.item ? 1 : 0.7),
                                       style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                        .background(Color.black.opacity(0.001))
                        .gesture(moveGesture(placement, layout: layout, settings: settings))
                }
            }
            .overlay(alignment: .topLeading) {
                if editor.editing { hideButton(placement.item) }
            }
            .overlay(alignment: .bottomTrailing) {
                if editor.editing { resizeHandle(placement, settings: settings) }
            }
            .overlay(alignment: .topTrailing) {
                if editor.editing {
                    Text(placement.span.text)
                        .font(NotchDesign.Typeface.numeric(9))
                        .foregroundStyle(NotchDesign.Ink.secondary)
                        .padding(5)
                        .allowsHitTesting(false)
                }
            }
            .scaleEffect(dragging == placement.item ? 1.04 : 1)
            .accessibilityAction(named: "Make wider") { adjust(placement, columns: 1, rows: 0) }
            .accessibilityAction(named: "Make narrower") { adjust(placement, columns: -1, rows: 0) }
            .accessibilityAction(named: "Make taller") { adjust(placement, columns: 0, rows: 1) }
            .accessibilityAction(named: "Make shorter") { adjust(placement, columns: 0, rows: -1) }
    }

    private func hideButton(_ item: NotchControlItem) -> some View {
        Button { NotchOverviewGrid.setHidden(item, true) } label: {
            Image(systemName: "minus.circle.fill")
                .font(.system(size: 15, weight: .semibold))
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, NotchDesign.Accent.red)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .offset(x: -5, y: -5)
        .help("Hide")
    }

    private func resizeHandle(_ placement: NotchOverviewGrid.Placement, settings: NotchOverviewGrid.Settings) -> some View {
        let cell = NotchOverviewGrid.cellWidth(width: width, settings: settings)
        return Image(systemName: "arrow.up.left.and.arrow.down.right")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 20, height: 20)
            .background(NotchDesign.Accent.violet, in: Circle())
            .offset(x: 4, y: 4)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let base = placement.span
                        let columns = base.columns + Int((value.translation.width / max(1, cell + settings.spacing)).rounded())
                        let rows = base.rows + Int((value.translation.height / max(1, settings.rowHeight + settings.spacing)).rounded())
                        resizing = placement.item
                        resizeSpan = NotchOverviewSpan(columns: min(settings.columns, max(1, columns)), rows: rows)
                    }
                    .onEnded { _ in
                        if let resizeSpan { NotchOverviewGrid.setSpan(resizeSpan, for: placement.item) }
                        resizing = nil
                        resizeSpan = nil
                    }
            )
            .help("Drag to resize")
    }

    private func moveGesture(_ placement: NotchOverviewGrid.Placement, layout: NotchOverviewGrid.Layout,
                             settings: NotchOverviewGrid.Settings) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { value in
                dragging = placement.item
                dragOffset = value.translation
            }
            .onEnded { value in
                defer { dragging = nil; dragOffset = .zero }
                let frame = NotchOverviewGrid.frame(of: placement, width: width, settings: settings)
                let drop = CGPoint(x: frame.midX + value.translation.width, y: frame.midY + value.translation.height)
                guard let target = layout.placements.first(where: {
                    $0.item != placement.item
                        && NotchOverviewGrid.frame(of: $0, width: width, settings: settings).contains(drop)
                })?.item,
                      let from = items.firstIndex(of: placement.item),
                      let to = items.firstIndex(of: target) else { return }
                // Forward drops land after the tile dropped on, backward ones before it.
                let before = from < to ? (to + 1 < items.count ? items[to + 1] : nil) : target
                NotchOverviewGrid.move(placement.item, before: before)
            }
    }

    private func adjust(_ placement: NotchOverviewGrid.Placement, columns: Int, rows: Int) {
        let span = NotchOverviewSpan(columns: min(settings.columns, max(1, placement.span.columns + columns)),
                                     rows: placement.span.rows + rows)
        NotchOverviewGrid.setSpan(span, for: placement.item)
    }

    /// Hidden controls this Mac can show, for the toolbar's add menu.
    private var addable: [NotchControlItem] {
        NotchControlItem.allCases.filter { NotchOverviewGrid.isHidden($0) && $0.isAvailable() }
    }

    private var toolbar: some View {
        HStack(spacing: 6) {
            stepper("square.grid.3x2", value: columns, label: "Columns") { columns = NotchOverviewGrid.clampColumns(columns + $0) }
            stepper("arrow.up.and.down", value: Int(rowHeight), label: "Row height") {
                rowHeight = NotchOverviewGrid.clamp(rowHeight + Double($0 * 4), to: NotchOverviewGrid.rowHeightRange,
                                                    fallback: NotchOverviewGrid.defaultRowHeight)
            }
            stepper("arrow.left.and.right", value: Int(spacing), label: "Gap") {
                spacing = NotchOverviewGrid.clamp(spacing + Double($0 * 2), to: NotchOverviewGrid.spacingRange,
                                                  fallback: NotchOverviewGrid.defaultSpacing)
            }
            Menu {
                if addable.isEmpty { Text("Nothing hidden") }
                ForEach(addable) { item in
                    Button { NotchOverviewGrid.setHidden(item, false) } label: {
                        Label(item.rawValue, systemImage: item.symbol)
                    }
                }
                Divider()
                Toggle("Fill gaps", isOn: $dense)
            } label: {
                Image(systemName: "plus").font(.system(size: 11, weight: .bold)).frame(width: 22, height: 22)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Add a hidden tile")
            Button { NotchOverviewGrid.resetLayout() } label: {
                Image(systemName: "arrow.counterclockwise").font(.system(size: 11, weight: .bold)).frame(width: 22, height: 22)
            }
            .buttonStyle(NotchButtonStyle(cornerRadius: 11))
            .help("Reset sizes")
            Button { editor.editing = false } label: {
                Text("Done").font(NotchDesign.Typeface.caption.weight(.bold))
                    .padding(.horizontal, 10).frame(height: 22)
                    .background(NotchDesign.Accent.violet, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.black.opacity(0.78), in: Capsule())
        .overlay { Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 0.5) }
        .foregroundStyle(.white)
    }

    private func stepper(_ symbol: String, value: Int, label: String, change: @escaping (Int) -> Void) -> some View {
        HStack(spacing: 2) {
            Button { change(-1) } label: { Image(systemName: "minus").frame(width: 18, height: 22) }
                .buttonStyle(.plain)
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).foregroundStyle(NotchDesign.Ink.secondary)
            Text("\(value)").font(NotchDesign.Typeface.numeric(10)).frame(minWidth: 16)
            Button { change(1) } label: { Image(systemName: "plus").frame(width: 18, height: 22) }
                .buttonStyle(.plain)
        }
        .font(.system(size: 10, weight: .bold))
        .padding(.horizontal, 4)
        .background(.white.opacity(0.08), in: Capsule())
        .help(label)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
        .accessibilityValue("\(value)")
        .accessibilityAdjustableAction { direction in
            change(direction == .increment ? 1 : -1)
        }
    }
}
