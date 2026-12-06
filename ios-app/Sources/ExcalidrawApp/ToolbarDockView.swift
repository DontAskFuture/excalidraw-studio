import SwiftUI
import ExcalidrawCore

/// Floating Excalidraw-style top tool dock with drawing tools, undo/redo, and zoom controls.
public struct ToolbarDockView: View {
    @ObservedObject public var sceneStore: SceneStore
    public var onUndo: () -> Void
    public var onRedo: () -> Void
    public var onDeleteSelection: (() -> Void)?
    public var onZoomIn: () -> Void
    public var onZoomOut: () -> Void
    public var onZoomReset: () -> Void
    public var onFitToContent: () -> Void

    public init(
        sceneStore: SceneStore,
        onUndo: @escaping () -> Void,
        onRedo: @escaping () -> Void,
        onDeleteSelection: (() -> Void)? = nil,
        onZoomIn: @escaping () -> Void,
        onZoomOut: @escaping () -> Void,
        onZoomReset: @escaping () -> Void,
        onFitToContent: @escaping () -> Void
    ) {
        self.sceneStore = sceneStore
        self.onUndo = onUndo
        self.onRedo = onRedo
        self.onDeleteSelection = onDeleteSelection
        self.onZoomIn = onZoomIn
        self.onZoomOut = onZoomOut
        self.onZoomReset = onZoomReset
        self.onFitToContent = onFitToContent
    }

    private static let toolOrder: [ToolType] = [
        .select,
        .hand,
        .rectangle,
        .diamond,
        .ellipse,
        .arrow,
        .line,
        .freedraw,
        .text,
        .eraser
    ]

    public var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                // Drawing & selection tools
                ForEach(Self.toolOrder) { tool in
                    toolButton(for: tool)
                }

                dividerBar

                // Undo / Redo
                Button(action: onUndo) {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 14, weight: .medium))
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .foregroundStyle(sceneStore.canUndo ? Color.primary : Color.secondary.opacity(0.4))
                .disabled(!sceneStore.canUndo)
                .help("Undo")
                .accessibilityLabel("Undo")

                Button(action: onRedo) {
                    Image(systemName: "arrow.uturn.forward")
                        .font(.system(size: 14, weight: .medium))
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .foregroundStyle(sceneStore.canRedo ? Color.primary : Color.secondary.opacity(0.4))
                .disabled(!sceneStore.canRedo)
                .help("Redo")
                .accessibilityLabel("Redo")

                let hasSelection = !sceneStore.selectedElementIDs.isEmpty
                Button {
                    if let onDeleteSelection {
                        onDeleteSelection()
                    } else {
                        sceneStore.deleteElements(ids: sceneStore.selectedElementIDs)
                    }
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 14, weight: hasSelection ? .semibold : .medium))
                        .foregroundStyle(hasSelection ? StudioPalette.dangerRed : Color.secondary.opacity(0.4))
                        .frame(width: 32, height: 32)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(hasSelection ? StudioPalette.dangerRed.opacity(0.12) : Color.clear)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!hasSelection)
                .help("Delete Selection (⌫)")
                .accessibilityLabel("Delete Selection")

                dividerBar

                // Zoom controls
                Button(action: onZoomOut) {
                    Image(systemName: "minus.magnifyingglass")
                        .font(.system(size: 14, weight: .medium))
                        .frame(width: 30, height: 32)
                }
                .buttonStyle(.plain)
                .help("Zoom Out")
                .accessibilityLabel("Zoom Out")

                Button(action: onZoomReset) {
                    Text("\(Int((sceneStore.camera.zoom * 100.0).rounded()))%")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .frame(minWidth: 44, minHeight: 30)
                        .padding(.horizontal, 4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Reset Zoom to 100%")
                .accessibilityLabel("Reset Zoom")

                Button(action: onZoomIn) {
                    Image(systemName: "plus.magnifyingglass")
                        .font(.system(size: 14, weight: .medium))
                        .frame(width: 30, height: 32)
                }
                .buttonStyle(.plain)
                .help("Zoom In")
                .accessibilityLabel("Zoom In")

                Button(action: onFitToContent) {
                    Image(systemName: "arrow.up.left.and.down.right.magnifyingglass")
                        .font(.system(size: 14, weight: .medium))
                        .frame(width: 30, height: 32)
                }
                .buttonStyle(.plain)
                .help("Fit Scene to Screen")
                .accessibilityLabel("Fit Scene to Screen")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.12), radius: 12, x: 0, y: 4)
    }

    private var dividerBar: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.12))
            .frame(width: 1, height: 20)
            .padding(.horizontal, 4)
    }

    @ViewBuilder
    private func toolButton(for tool: ToolType) -> some View {
        let isSelected = sceneStore.activeTool == tool
        Button {
            sceneStore.activeTool = tool
            if tool != .select {
                sceneStore.clearSelection()
            }
        } label: {
            Image(systemName: tool.symbolName)
                .font(.system(size: 15, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Color.white : Color.primary)
                .frame(width: 34, height: 34)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(isSelected ? StudioPalette.accentColor : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(tool.displayName)
        .accessibilityLabel(tool.displayName)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

public extension ToolType {
    var displayName: String {
        switch self {
        case .select: return "Select"
        case .hand: return "Hand (Pan)"
        case .rectangle: return "Rectangle"
        case .diamond: return "Diamond"
        case .ellipse: return "Ellipse"
        case .arrow: return "Arrow"
        case .line: return "Line"
        case .freedraw: return "Pencil / Freedraw"
        case .text: return "Text"
        case .eraser: return "Eraser"
        }
    }

    var symbolName: String {
        switch self {
        case .select: return "cursorarrow"
        case .hand: return "hand.draw"
        case .rectangle: return "rectangle"
        case .diamond: return "diamond"
        case .ellipse: return "circle"
        case .arrow: return "arrow.up.right"
        case .line: return "line.diagonal"
        case .freedraw: return "pencil.tip"
        case .text: return "textformat"
        case .eraser: return "eraser"
        }
    }

    var isDrawingShapeTool: Bool {
        switch self {
        case .rectangle, .diamond, .ellipse, .arrow, .line:
            return true
        default:
            return false
        }
    }
}
