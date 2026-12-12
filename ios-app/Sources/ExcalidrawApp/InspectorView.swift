import SwiftUI
import ExcalidrawCore
import ExcalidrawRenderer
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Compact Excalidraw-style floating inspector for stroke/fill color, stroke width,
/// stroke style, fill style, roughness, opacity, canvas background/grid, and selection actions.
public struct InspectorView: View {
    @ObservedObject public var sceneStore: SceneStore
    @Binding public var gridMode: CanvasGridMode
    public var isDarkMode: Bool
    public var defaultCanvasBackgroundHex: String
    public var onStyleChanged: () -> Void
    public var onCopySelection: (() -> Void)?
    public var onPasteClipboard: (() -> Void)?
    public var onSetDefaultBackground: ((String) -> Void)?
    public var onQuoteSelectionInAI: (() -> Void)?

    public init(
        sceneStore: SceneStore,
        gridMode: Binding<CanvasGridMode> = .constant(.dots),
        isDarkMode: Bool = false,
        defaultCanvasBackgroundHex: String = "#ffffff",
        onStyleChanged: @escaping () -> Void = {},
        onCopySelection: (() -> Void)? = nil,
        onPasteClipboard: (() -> Void)? = nil,
        onSetDefaultBackground: ((String) -> Void)? = nil,
        onQuoteSelectionInAI: (() -> Void)? = nil
    ) {
        self.sceneStore = sceneStore
        self._gridMode = gridMode
        self.isDarkMode = isDarkMode
        self.defaultCanvasBackgroundHex = defaultCanvasBackgroundHex
        self.onStyleChanged = onStyleChanged
        self.onCopySelection = onCopySelection
        self.onPasteClipboard = onPasteClipboard
        self.onSetDefaultBackground = onSetDefaultBackground
        self.onQuoteSelectionInAI = onQuoteSelectionInAI
    }

    private var primarySelection: ExcalidrawElement? {
        sceneStore.selectedElements.first
    }

    private var currentStrokeColor: String {
        primarySelection?.strokeColor ?? sceneStore.activeStrokeColor
    }

    private var currentBackgroundColor: String {
        primarySelection?.backgroundColor ?? sceneStore.activeBackgroundColor
    }

    private var currentStrokeWidth: Double {
        primarySelection?.strokeWidth ?? sceneStore.activeStrokeWidth
    }

    private var currentStrokeStyle: String {
        primarySelection?.strokeStyle ?? sceneStore.activeStrokeStyle
    }

    private var currentFillStyle: String {
        primarySelection?.fillStyle ?? sceneStore.activeFillStyle
    }

    private var currentRoughness: Double {
        primarySelection?.roughness ?? sceneStore.activeRoughness
    }

    private var currentOpacity: Double {
        primarySelection?.opacity ?? sceneStore.activeOpacity
    }

    private var currentFontSize: Double {
        if let textEl = sceneStore.selectedElements.first(where: { $0.type == .text }),
           let fs = textEl.fontSize {
            return fs
        }
        return sceneStore.activeFontSize
    }

    private var hasTextSelection: Bool {
        sceneStore.activeTool == .text || sceneStore.selectedElements.contains { el in
            if el.type == .text { return true }
            return sceneStore.document.activeElements.contains { $0.containerId == el.id && $0.type == .text }
        }
    }

    private var selectedLinearElements: [ExcalidrawElement] {
        sceneStore.selectedElements.filter { $0.type == .line || $0.type == .arrow }
    }

    private var hasLinearContext: Bool {
        sceneStore.activeTool == .line || sceneStore.activeTool == .arrow || !selectedLinearElements.isEmpty
    }

    private var currentLinearEdgeStyle: LinearEdgeStyle {
        if let linear = selectedLinearElements.first {
            let count = linear.packedPoints?.count ?? 2
            if ElementGeometry.isCurvedLinear(linear) {
                return .curved
            }
            return count > 2 ? .sharp : .straight
        }
        return sceneStore.activeLinearCurved ? .curved : .straight
    }

    public var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 14) {
                    // Header
                    HStack {
                        Text(primarySelection != nil ? "Selection Style" : "Tool Style")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !sceneStore.selectedElementIDs.isEmpty {
                            Text("\(sceneStore.selectedElementIDs.count) selected")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(StudioPalette.accentColor)
                        }
                    }

                    // Line / Curve Controls (shown whenever Line/Arrow tool or a Line/Arrow element is selected)
                    if hasLinearContext {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                sectionLabel("Line Type")
                                Spacer()
                                if selectedLinearElements.count == 1, let linear = selectedLinearElements.first {
                                    let count = linear.packedPoints?.count ?? 2
                                    Text("\(count) pts")
                                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            HStack(spacing: 6) {
                                linearStyleChip(label: "Straight", style: .straight)
                                linearStyleChip(label: "Sharp", style: .sharp)
                                linearStyleChip(label: "Curved", style: .curved)
                            }
                            if selectedLinearElements.count == 1, let linear = selectedLinearElements.first {
                                Button {
                                    let preferCurved = linear.roundness != nil || sceneStore.activeLinearCurved
                                    _ = sceneStore.addLinearBendPoint(id: linear.id, curved: preferCurved)
                                    onStyleChanged()
                                } label: {
                                    Label("Add Bend Point", systemImage: "plus.circle")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(StudioPalette.accentColor)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 5)
                                        .background(StudioPalette.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
                                }
                                .buttonStyle(.plain)

                                Text("Drag midpoints to bend · Double-click point to remove")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }

                    // Stroke color
                    sectionLabel("Stroke")
                    swatchGrid(
                        swatches: StudioPalette.strokeSwatches,
                        selectedHex: currentStrokeColor
                    ) { hex in
                        sceneStore.updateStyleOfSelectedElements(strokeColor: hex)
                        onStyleChanged()
                    }

                    // Background color
                    sectionLabel("Background")
                    swatchGrid(
                        swatches: StudioPalette.backgroundSwatches,
                        selectedHex: currentBackgroundColor
                    ) { hex in
                        sceneStore.updateStyleOfSelectedElements(backgroundColor: hex)
                        onStyleChanged()
                    }

                    // Fill Style
                    sectionLabel("Fill")
                    HStack(spacing: 6) {
                        fillStyleChip(label: "Solid", value: FillStyle.solid.rawValue, symbol: "square.fill")
                        fillStyleChip(label: "Hachure", value: FillStyle.hachure.rawValue, symbol: "line.3.horizontal")
                        fillStyleChip(label: "Cross", value: FillStyle.crossHatch.rawValue, symbol: "squareshape.split.2x2")
                    }

                    // Stroke Width
                    sectionLabel("Stroke Width")
                    HStack(spacing: 6) {
                        strokeWidthChip(label: "Thin", width: 1.0)
                        strokeWidthChip(label: "Bold", width: 2.0)
                        strokeWidthChip(label: "Extra", width: 4.0)
                    }

                    // Stroke Style
                    sectionLabel("Stroke Style")
                    HStack(spacing: 6) {
                        strokeStyleChip(label: "Solid", value: StrokeStyle.solid.rawValue, dash: [])
                        strokeStyleChip(label: "Dashed", value: StrokeStyle.dashed.rawValue, dash: [5, 3])
                        strokeStyleChip(label: "Dotted", value: StrokeStyle.dotted.rawValue, dash: [2, 3])
                    }

                    // Sloppiness / Roughness
                    sectionLabel("Sloppiness")
                    HStack(spacing: 6) {
                        roughnessChip(label: "Architect", value: 0.0)
                        roughnessChip(label: "Artist", value: 1.0)
                        roughnessChip(label: "Cartoon", value: 2.0)
                    }

                    // Font Size (contextual for text / shapes with bound labels)
                    if hasTextSelection {
                        sectionLabel("Font Size")
                        HStack(spacing: 6) {
                            fontSizeChip(label: "S", size: 16)
                            fontSizeChip(label: "M", size: 20)
                            fontSizeChip(label: "L", size: 28)
                            fontSizeChip(label: "XL", size: 36)
                        }
                    }

                    // Opacity
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            sectionLabel("Opacity")
                            Spacer()
                            Text("\(Int(currentOpacity.rounded()))%")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { currentOpacity },
                                set: { newVal in
                                    sceneStore.updateStyleOfSelectedElements(opacity: newVal.rounded())
                                    onStyleChanged()
                                }
                            ),
                            in: 10...100,
                            step: 5
                        )
                        .tint(StudioPalette.accentColor)
                    }

                    if sceneStore.selectedElementIDs.isEmpty {
                        Divider()
                        if let onPasteClipboard {
                            Button {
                                onPasteClipboard()
                            } label: {
                                Label("Paste from Clipboard", systemImage: "doc.on.clipboard")
                                    .font(.system(size: 12, weight: .medium))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 7)
                                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                        }
                        sectionLabel("Canvas Background")
                        HStack(spacing: 6) {
                            canvasBackgroundChip(hex: "#ffffff", label: isDarkMode ? "Dark" : "White")
                            canvasBackgroundChip(hex: "#f8f9fa", label: isDarkMode ? "Slate" : "Light")
                            canvasBackgroundChip(hex: "#fff9db", label: "Warm")
                            canvasBackgroundChip(hex: "#e7f5ff", label: "Blue")
                            canvasBackgroundChip(hex: "#ebfbee", label: "Mint")
                        }

                        HStack(spacing: 8) {
                            ColorPicker(
                                "Custom",
                                selection: canvasBackgroundColorBinding,
                                supportsOpacity: false
                            )
                            .font(.system(size: 11, weight: .medium))

                            Spacer(minLength: 4)

                            if let onSetDefaultBackground,
                               sceneStore.document.appState.viewBackgroundColor.lowercased() != defaultCanvasBackgroundHex.lowercased() {
                                Button("Set Default") {
                                    onSetDefaultBackground(sceneStore.document.appState.viewBackgroundColor)
                                }
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(StudioPalette.accentColor)
                                .buttonStyle(.plain)
                                .help("Use this background color for newly created scenes")
                            }
                        }

                        sectionLabel("Canvas Grid")
                        HStack(spacing: 6) {
                            gridModeChip(label: "None", mode: .none, symbol: "square")
                            gridModeChip(label: "Dots", mode: .dots, symbol: "circle.grid.2x2.fill")
                            gridModeChip(label: "Lines", mode: .lines, symbol: "grid")
                        }
                    }
                }
                .padding(12)
            }

            // Pinned non-scrolling selection action bar so Delete / Duplicate / Copy / Quote stay visible without scrolling.
            if !sceneStore.selectedElementIDs.isEmpty {
                Divider()
                VStack(spacing: 8) {
                    if let onQuoteSelectionInAI {
                        Button {
                            onQuoteSelectionInAI()
                        } label: {
                            Label("Quote in AI Chat", systemImage: "sparkles")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(StudioPalette.accentColor)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 7)
                                .background(StudioPalette.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                        .help("Attach selected element(s) to AI Chat (⇧⌘K)")
                    }
                    if onCopySelection != nil || onPasteClipboard != nil {
                        HStack(spacing: 8) {
                            if let onCopySelection {
                                Button {
                                    onCopySelection()
                                } label: {
                                    Label("Copy", systemImage: "doc.on.doc")
                                        .font(.system(size: 12, weight: .medium))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 7)
                                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                                }
                                .buttonStyle(.plain)
                            }
                            if let onPasteClipboard {
                                Button {
                                    onPasteClipboard()
                                } label: {
                                    Label("Paste", systemImage: "doc.on.clipboard")
                                        .font(.system(size: 12, weight: .medium))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 7)
                                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    HStack(spacing: 8) {
                        Button {
                            _ = sceneStore.duplicateSelectedElements()
                            onStyleChanged()
                        } label: {
                            Label("Duplicate", systemImage: "plus.square.on.square")
                                .font(.system(size: 12, weight: .medium))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 7)
                                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)

                        Button(role: .destructive) {
                            sceneStore.deleteElements(ids: sceneStore.selectedElementIDs)
                            onStyleChanged()
                        } label: {
                            Label("Delete", systemImage: "trash")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(StudioPalette.dangerRed)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 7)
                                .background(StudioPalette.dangerRed.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                        .help("Delete Selection (⌫)")
                    }
                }
                .padding(10)
            }
        }
        .frame(width: 224)
        .frame(maxHeight: 560)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.12), radius: 12, x: 0, y: 4)
    }

    private func linearStyleChip(label: String, style: LinearEdgeStyle) -> some View {
        let isSelected = currentLinearEdgeStyle == style
        return Button {
            sceneStore.setLinearStyle(ids: sceneStore.selectedElementIDs, style: style)
            onStyleChanged()
        } label: {
            VStack(spacing: 3) {
                LinearEdgePreviewShape(style: style)
                    .stroke(
                        isSelected ? Color.white : Color.primary,
                        style: SwiftUI.StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round)
                    )
                    .frame(width: 24, height: 12)
                Text(label)
                    .font(.system(size: 10, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? StudioPalette.accentColor : Color.primary.opacity(0.06))
            )
        }
        .buttonStyle(.plain)
    }

    private func sectionLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
    }

    private func swatchGrid(
        swatches: [ColorSwatch],
        selectedHex: String,
        onSelect: @escaping (String) -> Void
    ) -> some View {
        let normalizedSelected = selectedHex.lowercased()
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
            ForEach(swatches) { swatch in
                let isSelected = normalizedSelected == swatch.hex.lowercased()
                Button {
                    onSelect(swatch.hex)
                } label: {
                    ZStack {
                        if swatch.isTransparent {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.white)
                            Path { path in
                                path.move(to: CGPoint(x: 4, y: 20))
                                path.addLine(to: CGPoint(x: 20, y: 4))
                            }
                            .stroke(Color.red.opacity(0.75), lineWidth: 1.5)
                        } else {
                            let displayHex = isDarkMode ? ColorParser.darkModeHex(swatch.hex) : swatch.hex
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color(studioHex: displayHex))
                        }
                    }
                    .frame(height: 24)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(
                                isSelected ? StudioPalette.accentColor : Color.primary.opacity(0.18),
                                lineWidth: isSelected ? 2.2 : 1
                            )
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(swatch.name)
            }
        }
    }

    private func strokeWidthChip(label: String, width: Double) -> some View {
        let isSelected = abs(currentStrokeWidth - width) < 0.25
        return Button {
            sceneStore.updateStyleOfSelectedElements(strokeWidth: width)
            onStyleChanged()
        } label: {
            VStack(spacing: 3) {
                Capsule()
                    .fill(isSelected ? Color.white : Color.primary)
                    .frame(width: 24, height: CGFloat(max(1.5, width)))
                Text(label)
                    .font(.system(size: 10, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? StudioPalette.accentColor : Color.primary.opacity(0.06))
            )
        }
        .buttonStyle(.plain)
    }

    private func strokeStyleChip(label: String, value: String, dash: [CGFloat]) -> some View {
        let isSelected = currentStrokeStyle == value
        return Button {
            sceneStore.updateStyleOfSelectedElements(strokeStyle: value)
            onStyleChanged()
        } label: {
            VStack(spacing: 3) {
                LinePreviewShape()
                    .stroke(
                        isSelected ? Color.white : Color.primary,
                        style: SwiftUI.StrokeStyle(lineWidth: 2, lineCap: .round, dash: dash)
                    )
                    .frame(width: 26, height: 4)
                Text(label)
                    .font(.system(size: 10, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? StudioPalette.accentColor : Color.primary.opacity(0.06))
            )
        }
        .buttonStyle(.plain)
    }

    private func fillStyleChip(label: String, value: String, symbol: String) -> some View {
        let isSelected = currentFillStyle == value
        return Button {
            sceneStore.updateStyleOfSelectedElements(fillStyle: value)
            onStyleChanged()
        } label: {
            VStack(spacing: 2) {
                Image(systemName: symbol)
                    .font(.system(size: 11))
                Text(label)
                    .font(.system(size: 10, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? StudioPalette.accentColor : Color.primary.opacity(0.06))
            )
        }
        .buttonStyle(.plain)
    }

    private func roughnessChip(label: String, value: Double) -> some View {
        let isSelected = abs(currentRoughness - value) < 0.25
        return Button {
            sceneStore.updateStyleOfSelectedElements(roughness: value)
            onStyleChanged()
        } label: {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .foregroundStyle(isSelected ? Color.white : Color.primary)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isSelected ? StudioPalette.accentColor : Color.primary.opacity(0.06))
                )
        }
        .buttonStyle(.plain)
    }

    private func fontSizeChip(label: String, size: Double) -> some View {
        let isSelected = abs(currentFontSize - size) < 1.0
        return Button {
            sceneStore.updateStyleOfSelectedElements(fontSize: size)
            onStyleChanged()
        } label: {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .foregroundStyle(isSelected ? Color.white : Color.primary)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isSelected ? StudioPalette.accentColor : Color.primary.opacity(0.06))
                )
        }
        .buttonStyle(.plain)
    }

    private var canvasBackgroundColorBinding: Binding<Color> {
        Binding(
            get: {
                let stored = sceneStore.document.appState.viewBackgroundColor
                let displayHex = isDarkMode ? ColorParser.darkModeHex(stored) : stored
                return Color(studioHex: displayHex)
            },
            set: { newColor in
                guard let pickedHex = Self.hexString(from: newColor) else { return }
                let canonicalHex = isDarkMode ? ColorParser.lightModeHexFromDarkDisplay(pickedHex) : pickedHex
                if canonicalHex.lowercased() != sceneStore.document.appState.viewBackgroundColor.lowercased() {
                    sceneStore.setViewBackgroundColor(canonicalHex)
                    onStyleChanged()
                }
            }
        )
    }

    private func canvasBackgroundChip(hex: String, label: String) -> some View {
        let isSelected = sceneStore.document.appState.viewBackgroundColor.lowercased() == hex.lowercased()
        let displayHex = isDarkMode ? ColorParser.darkModeHex(hex) : hex
        return Button {
            sceneStore.setViewBackgroundColor(hex)
            onStyleChanged()
        } label: {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color(studioHex: displayHex))
                .frame(height: 24)
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(
                            isSelected ? StudioPalette.accentColor : Color.primary.opacity(0.22),
                            lineWidth: isSelected ? 2.2 : 1
                        )
                )
        }
        .buttonStyle(.plain)
        .help("Canvas \(label)")
        .accessibilityLabel("Canvas \(label)")
    }

    private func gridModeChip(label: String, mode: CanvasGridMode, symbol: String) -> some View {
        let isSelected = gridMode == mode
        return Button {
            gridMode = mode
        } label: {
            VStack(spacing: 2) {
                Image(systemName: symbol)
                    .font(.system(size: 11))
                Text(label)
                    .font(.system(size: 10, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? StudioPalette.accentColor : Color.primary.opacity(0.06))
            )
        }
        .buttonStyle(.plain)
    }

    private static func hexString(from color: Color) -> String? {
        #if canImport(AppKit)
        guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        let r = Int((min(max(rgb.redComponent, 0), 1) * 255.0).rounded())
        let g = Int((min(max(rgb.greenComponent, 0), 1) * 255.0).rounded())
        let b = Int((min(max(rgb.blueComponent, 0), 1) * 255.0).rounded())
        return String(format: "#%02x%02x%02x", r, g, b)
        #elseif canImport(UIKit)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
        return String(
            format: "#%02x%02x%02x",
            Int((min(max(r, 0), 1) * 255.0).rounded()),
            Int((min(max(g, 0), 1) * 255.0).rounded()),
            Int((min(max(b, 0), 1) * 255.0).rounded())
        )
        #else
        return nil
        #endif
    }
}

private struct LinePreviewShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        return path
    }
}

private struct LinearEdgePreviewShape: Shape {
    let style: LinearEdgeStyle

    func path(in rect: CGRect) -> Path {
        var path = Path()
        switch style {
        case .straight:
            path.move(to: CGPoint(x: rect.minX + 1, y: rect.maxY - 2))
            path.addLine(to: CGPoint(x: rect.maxX - 1, y: rect.minY + 2))
        case .sharp:
            path.move(to: CGPoint(x: rect.minX + 1, y: rect.maxY - 2))
            path.addLine(to: CGPoint(x: rect.midX, y: rect.minY + 2))
            path.addLine(to: CGPoint(x: rect.maxX - 1, y: rect.maxY - 2))
        case .curved:
            path.move(to: CGPoint(x: rect.minX + 1, y: rect.maxY - 2))
            path.addQuadCurve(
                to: CGPoint(x: rect.maxX - 1, y: rect.maxY - 2),
                control: CGPoint(x: rect.midX, y: rect.minY - 3)
            )
        }
        return path
    }
}
