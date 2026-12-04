import SwiftUI
import ExcalidrawCore

/// Compact Excalidraw-style floating inspector for stroke/fill color, stroke width,
/// stroke style, fill style, roughness, opacity, and selection actions.
public struct InspectorView: View {
    @ObservedObject public var sceneStore: SceneStore
    public var onStyleChanged: () -> Void
    public var onCopySelection: (() -> Void)?
    public var onPasteClipboard: (() -> Void)?

    public init(
        sceneStore: SceneStore,
        onStyleChanged: @escaping () -> Void = {},
        onCopySelection: (() -> Void)? = nil,
        onPasteClipboard: (() -> Void)? = nil
    ) {
        self.sceneStore = sceneStore
        self.onStyleChanged = onStyleChanged
        self.onCopySelection = onCopySelection
        self.onPasteClipboard = onPasteClipboard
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

    public var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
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

                // Actions when elements are selected
                if !sceneStore.selectedElementIDs.isEmpty {
                    Divider()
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
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(StudioPalette.dangerRed)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 7)
                                .background(StudioPalette.dangerRed.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                    }
                } else {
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
                        canvasBackgroundChip(hex: "#ffffff", label: "White")
                        canvasBackgroundChip(hex: "#f8f9fa", label: "Light")
                        canvasBackgroundChip(hex: "#fff9db", label: "Warm")
                        canvasBackgroundChip(hex: "#121212", label: "Dark")
                    }
                }
            }
            .padding(12)
        }
        .frame(width: 224)
        .frame(maxHeight: 520)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.12), radius: 12, x: 0, y: 4)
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
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color(studioHex: swatch.hex))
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

    private func canvasBackgroundChip(hex: String, label: String) -> some View {
        let isSelected = sceneStore.document.appState.viewBackgroundColor.lowercased() == hex.lowercased()
        return Button {
            sceneStore.setViewBackgroundColor(hex)
            onStyleChanged()
        } label: {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color(studioHex: hex))
                .frame(height: 24)
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(
                            isSelected ? StudioPalette.accentColor : Color.primary.opacity(0.2),
                            lineWidth: isSelected ? 2 : 1
                        )
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Canvas \(label)")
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
