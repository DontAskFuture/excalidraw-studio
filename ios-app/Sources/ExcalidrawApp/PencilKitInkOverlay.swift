#if canImport(UIKit)
import SwiftUI
import UIKit
import PencilKit
import ExcalidrawCore

/// Transparent `PKCanvasView` subclass that passes non-pencil finger touches through to
/// the underlying Metal canvas when Apple Pencil palm rejection (`pencilOnly`) is active,
/// enabling simultaneous ~9ms hardware-predicted PencilKit inking and 120Hz finger pan/zoom.
final class PassthroughPKCanvasView: PKCanvasView {
    var pencilOnlyDrawing: Bool = true

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled else { return nil }
        if let touches = event?.allTouches, !touches.isEmpty {
            let allNonPencil = touches.allSatisfy { $0.type != .pencil }
            if allNonPencil && (pencilOnlyDrawing || touches.count >= 2) {
                return nil
            }
        }
        return super.hitTest(point, with: event)
    }
}

/// Transparent PencilKit ink overlay active ONLY while `ToolType.freedraw` is selected.
/// Provides ~9ms hardware-predicted 120Hz Apple Pencil ink during active strokes, then
/// converts each finished `PKStroke` into a native Excalidraw `freedraw` element via
/// `FreehandConverter` on pen-lift and immediately clears the transient PencilKit layer.
public struct PencilKitInkOverlay: UIViewRepresentable {
    public var isActive: Bool
    public var pencilOnly: Bool
    public var strokeColorHex: String
    public var strokeWidth: Double
    public var opacity: Double
    public var camera: CanvasCamera
    public var onCommitElement: (ExcalidrawElement) -> Void

    public init(
        isActive: Bool,
        pencilOnly: Bool,
        strokeColorHex: String,
        strokeWidth: Double,
        opacity: Double,
        camera: CanvasCamera,
        onCommitElement: @escaping (ExcalidrawElement) -> Void
    ) {
        self.isActive = isActive
        self.pencilOnly = pencilOnly
        self.strokeColorHex = strokeColorHex
        self.strokeWidth = strokeWidth
        self.opacity = opacity
        self.camera = camera
        self.onCommitElement = onCommitElement
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    public func makeUIView(context: Context) -> PKCanvasView {
        let canvas = PassthroughPKCanvasView()
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.isScrollEnabled = false
        canvas.minimumZoomScale = 1.0
        canvas.maximumZoomScale = 1.0
        canvas.bounces = false
        canvas.bouncesZoom = false
        canvas.delegate = context.coordinator
        configure(canvas)
        return canvas
    }

    public func updateUIView(_ uiView: PKCanvasView, context: Context) {
        context.coordinator.parent = self
        configure(uiView)
        if !isActive && !uiView.drawing.strokes.isEmpty {
            context.coordinator.clearTransientDrawing(in: uiView)
        }
    }

    private func configure(_ canvas: PKCanvasView) {
        canvas.isUserInteractionEnabled = isActive
        if let passthrough = canvas as? PassthroughPKCanvasView {
            passthrough.pencilOnlyDrawing = pencilOnly
        }
        canvas.drawingPolicy = pencilOnly ? .pencilOnly : .anyInput

        let rgba = RGBAColor(hex: strokeColorHex, opacity: opacity)
            ?? RGBAColor(r: 0.12, g: 0.12, b: 0.12, a: 1.0)
        let uiColor = UIColor(
            red: CGFloat(rgba.r),
            green: CGFloat(rgba.g),
            blue: CGFloat(rgba.b),
            alpha: CGFloat(rgba.a)
        )
        let visualWidth = CGFloat(max(1.5, strokeWidth * camera.zoom * 1.4))
        canvas.tool = PKInkingTool(.pen, color: uiColor, width: visualWidth)
    }

    @MainActor
    public final class Coordinator: NSObject, PKCanvasViewDelegate {
        var parent: PencilKitInkOverlay
        private var isClearing = false

        init(parent: PencilKitInkOverlay) {
            self.parent = parent
        }

        func clearTransientDrawing(in canvasView: PKCanvasView) {
            isClearing = true
            canvasView.drawing = PKDrawing()
            isClearing = false
        }

        public func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            guard !isClearing else { return }
            let strokes = canvasView.drawing.strokes
            guard !strokes.isEmpty else { return }

            let camera = parent.camera
            let strokeColor = parent.strokeColorHex
            let strokeWidth = parent.strokeWidth
            let opacity = parent.opacity

            var committed: [ExcalidrawElement] = []
            committed.reserveCapacity(strokes.count)

            for stroke in strokes {
                let transform = stroke.transform
                var freehandPoints: [FreehandPoint] = []
                var hasPressureVariation = false
                var firstForce: CGFloat?

                let interpolated = stroke.path.interpolatedPoints(by: .distance(2.0))
                for pkPoint in interpolated {
                    let viewPt = pkPoint.location.applying(transform)
                    let scenePt = camera.screenToScene(viewPt)

                    let rawForce = pkPoint.force
                    if let first = firstForce {
                        if abs(rawForce - first) > 0.02 {
                            hasPressureVariation = true
                        }
                    } else {
                        firstForce = rawForce
                    }

                    // Apple Pencil force is typically 0.0...4.0; normalize gently into [0.1, 1.0].
                    let normalizedPressure: Double
                    if rawForce > 0.001 {
                        normalizedPressure = min(max(Double(rawForce) * 0.45, 0.1), 1.0)
                    } else {
                        normalizedPressure = 0.5
                    }

                    freehandPoints.append(
                        FreehandPoint(
                            x: Double(scenePt.x),
                            y: Double(scenePt.y),
                            pressure: normalizedPressure,
                            timestamp: pkPoint.timeOffset
                        )
                    )
                }

                // Fallback for very short tap strokes where interpolatedPoints may be empty.
                if freehandPoints.isEmpty && stroke.path.count > 0 {
                    for idx in 0..<stroke.path.count {
                        let pkPoint = stroke.path[idx]
                        let viewPt = pkPoint.location.applying(transform)
                        let scenePt = camera.screenToScene(viewPt)
                        let normalizedPressure = pkPoint.force > 0.001
                            ? min(max(Double(pkPoint.force) * 0.45, 0.1), 1.0)
                            : 0.5
                        freehandPoints.append(
                            FreehandPoint(
                                x: Double(scenePt.x),
                                y: Double(scenePt.y),
                                pressure: normalizedPressure,
                                timestamp: pkPoint.timeOffset
                            )
                        )
                    }
                }

                let epsilon = max(0.6, 1.2 / max(camera.zoom, 0.25))
                if let element = FreehandConverter.toElement(
                    points: freehandPoints,
                    strokeColor: strokeColor,
                    strokeWidth: strokeWidth,
                    opacity: opacity,
                    epsilon: epsilon,
                    smoothPasses: 1,
                    simulatePressure: !hasPressureVariation
                ) {
                    committed.append(element)
                }
            }

            // Clear the transient PencilKit layer before publishing so Metal renders the final stroke.
            clearTransientDrawing(in: canvasView)

            for element in committed {
                parent.onCommitElement(element)
            }
        }
    }
}
#endif
