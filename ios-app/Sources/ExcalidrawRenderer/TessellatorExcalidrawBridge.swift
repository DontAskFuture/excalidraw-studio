import CoreGraphics
import CoreText
import ExcalidrawCore
import Foundation
import simd

/// Resolved scene-space layout for rendering an Excalidraw `text` element
/// (standalone, container-bound inside a shape, or bound as an arrow label).
public struct ResolvedTextLayout: Sendable, Equatable {
    public let text: String
    public let fontFamily: Int
    public let fontSize: Double
    public let lineHeight: Double
    public let colorHex: String
    public let opacity: Double
    public let textAlign: String
    /// Unrotated top-left scene-space box where text glyphs are positioned.
    public let contentRect: CGRect
    /// Optional wrapping constraint width (used when bound inside a shape container or fixed-width text box).
    public let maxWidth: Double?
    /// Rotation angle in radians around `rotationCenter`.
    public let angle: Double
    /// Pivot point in scene coordinates for rotation.
    public let rotationCenter: CGPoint
    /// True when bound to an arrow/line so renderers can draw a subtle background pill behind the label.
    public let drawsBackgroundPill: Bool
}

public extension Tessellator {

    // MARK: - ExcalidrawCore Element & SketchPrimitive Tessellation

    /// Converts a single `ExcalidrawCore.SketchPrimitive` into GPU-ready fill & stroke vertices.
    static func tessellate(primitive: SketchPrimitive) -> TessellatedMesh {
        switch primitive {
        case let .fillPolygon(points, color, opacity):
            guard !ColorParser.isTransparent(color), points.count >= 3 else {
                return TessellatedMesh()
            }
            let rgba = ColorParser.parseRGBA(color, opacityPercent: opacity)
            guard rgba.w > 0.0001 else { return TessellatedMesh() }
            let simdPts = points.map { SIMD2<Float>(Float($0.x), Float($0.y)) }
            let fillVerts = triangulatePolygon(simdPts, color: rgba)
            return TessellatedMesh(fillVertices: fillVerts)

        case let .strokePolyline(points, closed, color, strokeWidth, strokeStyle, opacity):
            guard !ColorParser.isTransparent(color), !points.isEmpty else {
                return TessellatedMesh()
            }
            let rgba = ColorParser.parseRGBA(color, opacityPercent: opacity)
            guard rgba.w > 0.0001 else { return TessellatedMesh() }
            let width = Float(max(strokeWidth, 0.5))
            let simdPts = points.map { SIMD2<Float>(Float($0.x), Float($0.y)) }

            let styleLower = strokeStyle.lowercased()
            if styleLower == "dashed" || styleLower == "dotted" {
                let segments = subdivideDashedPolyline(
                    simdPts,
                    strokeStyle: styleLower,
                    strokeWidth: width,
                    closed: closed
                )
                var strokes: [CanvasVertex] = []
                for seg in segments {
                    strokes.append(contentsOf: tessellatePolyline(seg, width: width, color: rgba, closed: false))
                }
                return TessellatedMesh(strokeVertices: strokes)
            } else {
                let strokes = tessellatePolyline(simdPts, width: width, color: rgba, closed: closed)
                return TessellatedMesh(strokeVertices: strokes)
            }

        case let .variableWidthStroke(samples, color, opacity):
            guard !ColorParser.isTransparent(color), !samples.isEmpty else {
                return TessellatedMesh()
            }
            let rgba = ColorParser.parseRGBA(color, opacityPercent: opacity)
            guard rgba.w > 0.0001 else { return TessellatedMesh() }
            let pts = samples.map { SIMD2<Float>(Float($0.point.x), Float($0.point.y)) }
            let halfWidths = samples.map { Float(max($0.width * 0.5, 0.25)) }
            let ribbon = tessellateFreedrawRibbon(points: pts, halfWidths: halfWidths, color: rgba)
            return TessellatedMesh(strokeVertices: ribbon)
        }
    }

    /// Converts an array of `SketchPrimitive` values into a merged `TessellatedMesh`.
    static func tessellate(primitives: [SketchPrimitive]) -> TessellatedMesh {
        var combined = TessellatedMesh()
        for primitive in primitives {
            combined.append(tessellate(primitive: primitive))
        }
        return combined
    }

    /// Generates sketchy geometry via `RoughGenerator.generate(for:)` and tessellates `element` into GPU vertices.
    static func tessellate(element: ExcalidrawElement) -> TessellatedMesh {
        guard !element.isDeleted else { return TessellatedMesh() }
        let primitives = RoughGenerator.generate(for: element)
        return tessellate(primitives: primitives)
    }

    /// Tessellates the selection bounding box, 8 resize handles, rotation handle, multi-selection
    /// per-element outlines, linear vertex/midpoint bend handles, and optional drag marquee rectangle.
    static func tessellateSelection(
        elements: [ExcalidrawElement],
        selectedIDs: Set<String>,
        zoom: Float,
        marqueeRect: CGRect? = nil,
        focusedLinearPointIndex: Int? = nil,
        accentColor: SIMD4<Float> = SIMD4<Float>(0.412, 0.396, 0.859, 1.0)
    ) -> TessellatedMesh {
        var mesh = TessellatedMesh()
        let selected = elements.filter { !$0.isDeleted && selectedIDs.contains($0.id) }

        if !selected.isEmpty {
            let safeZoom = max(zoom, 0.05)

            // Single selected line or arrow: render Excalidraw-native circular vertex handles
            // + draggable segment midpoint bend handles so any straight line bends smoothly into a curve.
            if selected.count == 1,
               let single = selected.first,
               (single.type == .line || single.type == .arrow) {
                mesh.append(
                    tessellateLinearSelection(
                        element: single,
                        zoom: safeZoom,
                        focusedPointIndex: focusedLinearPointIndex,
                        accentColor: accentColor
                    )
                )
            } else {
                var unionBounds: CGRect?

                // Draw faint per-element outlines when multiple elements are selected.
                if selected.count > 1 {
                    let subtleAccent = SIMD4<Float>(accentColor.x, accentColor.y, accentColor.z, 0.45)
                    let thinWidth = 1.0 / safeZoom
                    for el in selected {
                        let box = ElementGeometry.rotatedBoundingBox(of: el)
                        let corners: [SIMD2<Float>] = [
                            SIMD2<Float>(Float(box.minX), Float(box.minY)),
                            SIMD2<Float>(Float(box.maxX), Float(box.minY)),
                            SIMD2<Float>(Float(box.maxX), Float(box.maxY)),
                            SIMD2<Float>(Float(box.minX), Float(box.maxY)),
                        ]
                        mesh.strokeVertices.append(
                            contentsOf: tessellatePolyline(corners, width: thinWidth, color: subtleAccent, closed: true)
                        )
                    }
                }

                for el in selected {
                    let box = ElementGeometry.rotatedBoundingBox(of: el)
                    unionBounds = unionBounds.map { $0.union(box) } ?? box
                }

                if let bounds = unionBounds {
                    mesh.append(tessellateSelectionBox(bounds: bounds, zoom: safeZoom, accentColor: accentColor))
                }
            }
        }

        if let marquee = marqueeRect {
            mesh.append(tessellateMarquee(rect: marquee, zoom: zoom, accentColor: accentColor))
        }

        return mesh
    }

    /// Tessellates interactive vertex control handles and segment midpoint `+` bend handles for a `.line` or `.arrow`.
    static func tessellateLinearSelection(
        element: ExcalidrawElement,
        zoom: Float,
        focusedPointIndex: Int? = nil,
        accentColor: SIMD4<Float> = SIMD4<Float>(0.412, 0.396, 0.859, 1.0),
        handleFillColor: SIMD4<Float> = SIMD4<Float>(1.0, 1.0, 1.0, 1.0)
    ) -> TessellatedMesh {
        let safeZoom = max(zoom, 0.05)
        let vertexPts = ElementGeometry.linearScenePoints(of: element)
        guard vertexPts.count >= 2 else { return TessellatedMesh() }

        let midPts = ElementGeometry.linearSegmentMidpoints(of: element)
        var strokes: [CanvasVertex] = []

        // Subtle control-polygon cage when editing a multi-point curved line so control points stay easy to orient.
        if ElementGeometry.isCurvedLinear(element) {
            let cagePts = vertexPts.map { SIMD2<Float>(Float($0.x), Float($0.y)) }
            let cageColor = SIMD4<Float>(accentColor.x, accentColor.y, accentColor.z, 0.28)
            strokes.append(contentsOf: tessellatePolyline(cagePts, width: 1.0 / safeZoom, color: cageColor, closed: false))
        }

        // Segment midpoint `+` bend handles (grab & drag to insert a bend point / convert straight line to curve).
        let midOuterR = 5.0 / safeZoom
        let midInnerR = max(midOuterR - 1.35 / safeZoom, midOuterR * 0.62)
        let midStrokeColor = SIMD4<Float>(accentColor.x, accentColor.y, accentColor.z, 0.78)
        let midFillColor = SIMD4<Float>(handleFillColor.x, handleFillColor.y, handleFillColor.z, 0.92)
        let plusHalf = 2.2 / safeZoom
        let plusStrokeW = 1.25 / safeZoom

        for m in midPts {
            let c = SIMD2<Float>(Float(m.x), Float(m.y))
            strokes.append(contentsOf: tessellateRoundDisc(center: c, radius: midOuterR, color: midStrokeColor, segments: 14))
            strokes.append(contentsOf: tessellateRoundDisc(center: c, radius: midInnerR, color: midFillColor, segments: 14))
            strokes.append(contentsOf: tessellatePolyline(
                [SIMD2(c.x - plusHalf, c.y), SIMD2(c.x + plusHalf, c.y)],
                width: plusStrokeW,
                color: midStrokeColor,
                closed: false
            ))
            strokes.append(contentsOf: tessellatePolyline(
                [SIMD2(c.x, c.y - plusHalf), SIMD2(c.x, c.y + plusHalf)],
                width: plusStrokeW,
                color: midStrokeColor,
                closed: false
            ))
        }

        // Primary vertex handles (endpoints + interior bend points).
        let vertOuterR = 6.0 / safeZoom
        let vertInnerR = max(vertOuterR - 1.75 / safeZoom, vertOuterR * 0.62)
        let focusedHaloR = 8.5 / safeZoom
        let focusedHaloColor = SIMD4<Float>(accentColor.x, accentColor.y, accentColor.z, 0.25)

        for (idx, pt) in vertexPts.enumerated() {
            let c = SIMD2<Float>(Float(pt.x), Float(pt.y))
            if focusedPointIndex == idx {
                strokes.append(contentsOf: tessellateRoundDisc(center: c, radius: focusedHaloR, color: focusedHaloColor, segments: 16))
                strokes.append(contentsOf: tessellateRoundDisc(center: c, radius: vertOuterR, color: accentColor, segments: 16))
                strokes.append(contentsOf: tessellateRoundDisc(center: c, radius: vertInnerR * 0.55, color: handleFillColor, segments: 12))
            } else {
                strokes.append(contentsOf: tessellateRoundDisc(center: c, radius: vertOuterR, color: accentColor, segments: 16))
                strokes.append(contentsOf: tessellateRoundDisc(center: c, radius: vertInnerR, color: handleFillColor, segments: 16))
            }
        }

        return TessellatedMesh(strokeVertices: strokes)
    }

    /// Tessellates anchor dots for an in-progress multi-point `.line` / `.arrow` draft so clicked points are clearly visible.
    static func tessellateLinearDraftHandles(
        element: ExcalidrawElement,
        zoom: Float,
        accentColor: SIMD4<Float> = SIMD4<Float>(0.412, 0.396, 0.859, 1.0)
    ) -> TessellatedMesh {
        let safeZoom = max(zoom, 0.05)
        let pts = ElementGeometry.linearScenePoints(of: element)
        guard pts.count >= 2 else { return TessellatedMesh() }

        let outerR = 4.75 / safeZoom
        let innerR = max(outerR - 1.5 / safeZoom, outerR * 0.6)
        let fill = SIMD4<Float>(1.0, 1.0, 1.0, 1.0)
        var strokes: [CanvasVertex] = []
        // Highlight all committed points (all except the live trailing hover endpoint).
        let committedCount = max(pts.count - 1, 1)
        for i in 0..<committedCount {
            let c = SIMD2<Float>(Float(pts[i].x), Float(pts[i].y))
            strokes.append(contentsOf: tessellateRoundDisc(center: c, radius: outerR, color: accentColor, segments: 14))
            strokes.append(contentsOf: tessellateRoundDisc(center: c, radius: innerR, color: fill, segments: 14))
        }
        return TessellatedMesh(strokeVertices: strokes)
    }

    // MARK: - Shared Text Layout Resolution (Metal & CoreGraphics/SVG)

    /// Computes exact scene-space placement for standalone, container-bound, and arrow-bound text elements.
    static func resolveTextLayout(
        for element: ExcalidrawElement,
        elementsByID: [String: ExcalidrawElement]
    ) -> ResolvedTextLayout? {
        guard !element.isDeleted, element.type == .text else { return nil }
        let rawText = element.text ?? ""
        guard !rawText.isEmpty else { return nil }

        let fontSize = max(element.fontSize ?? 20.0, 4.0)
        let fontFamily = element.fontFamily ?? 5
        let lineHeight = max(element.lineHeight ?? 1.25, 0.8)
        let colorHex = element.strokeColor
        let opacity = element.opacity

        if let cid = element.containerId,
           let container = elementsByID[cid],
           !container.isDeleted {
            if container.type == .arrow || container.type == .line {
                let midpoint = polylineMidpoint(of: container)
                let align = element.textAlign ?? TextAlign.center.rawValue
                let measured = measureText(
                    rawText,
                    fontFamily: fontFamily,
                    fontSize: fontSize,
                    lineHeight: lineHeight,
                    textAlign: align,
                    maxWidth: nil
                )
                let rect = CGRect(
                    x: midpoint.x - measured.width * 0.5,
                    y: midpoint.y - measured.height * 0.5,
                    width: measured.width,
                    height: measured.height
                )
                return ResolvedTextLayout(
                    text: rawText,
                    fontFamily: fontFamily,
                    fontSize: fontSize,
                    lineHeight: lineHeight,
                    colorHex: colorHex,
                    opacity: opacity,
                    textAlign: align,
                    contentRect: rect,
                    maxWidth: nil,
                    angle: 0,
                    rotationCenter: midpoint,
                    drawsBackgroundPill: true
                )
            } else {
                // Bound inside shape container (rectangle, ellipse, diamond, frame).
                let cBox = ElementGeometry.boundingBox(of: container)
                let padX: CGFloat
                let padY: CGFloat
                switch container.type {
                case .diamond:
                    padX = max(cBox.width * 0.22, 8)
                    padY = max(cBox.height * 0.22, 6)
                case .ellipse:
                    padX = max(cBox.width * 0.14, 8)
                    padY = max(cBox.height * 0.14, 6)
                default:
                    padX = min(10, cBox.width * 0.15)
                    padY = min(8, cBox.height * 0.15)
                }

                let innerW = max(cBox.width - padX * 2.0, 16.0)
                let innerH = max(cBox.height - padY * 2.0, 12.0)
                let align = element.textAlign ?? TextAlign.center.rawValue
                let vAlign = (element.verticalAlign ?? VerticalAlign.middle.rawValue).lowercased()

                let measured = measureText(
                    rawText,
                    fontFamily: fontFamily,
                    fontSize: fontSize,
                    lineHeight: lineHeight,
                    textAlign: align,
                    maxWidth: Double(innerW)
                )

                let contentW = max(innerW, measured.width)
                let contentH = measured.height
                let x = cBox.midX - contentW * 0.5
                let y: CGFloat
                switch vAlign {
                case "top":
                    y = cBox.minY + padY
                case "bottom":
                    y = cBox.maxY - padY - contentH
                default:
                    y = cBox.midY - contentH * 0.5
                }

                let rect = CGRect(x: x, y: y, width: contentW, height: max(contentH, min(innerH, contentH)))
                return ResolvedTextLayout(
                    text: rawText,
                    fontFamily: fontFamily,
                    fontSize: fontSize,
                    lineHeight: lineHeight,
                    colorHex: colorHex,
                    opacity: opacity,
                    textAlign: align,
                    contentRect: rect,
                    maxWidth: Double(innerW),
                    angle: container.angle,
                    rotationCenter: CGPoint(x: cBox.midX, y: cBox.midY),
                    drawsBackgroundPill: false
                )
            }
        }

        // Standalone text element.
        let box = ElementGeometry.boundingBox(of: element)
        let align = element.textAlign ?? TextAlign.left.rawValue
        let wrapWidth: Double? = (element.autoResize == false && box.width > 1) ? Double(box.width) : nil
        let measured = measureText(
            rawText,
            fontFamily: fontFamily,
            fontSize: fontSize,
            lineHeight: lineHeight,
            textAlign: align,
            maxWidth: wrapWidth
        )

        let finalW = max(box.width, measured.width)
        let finalH = max(box.height, measured.height)
        let x: CGFloat
        switch align.lowercased() {
        case "center":
            x = box.midX - finalW * 0.5
        case "right":
            x = box.maxX - finalW
        default:
            x = box.minX
        }
        let rect = CGRect(x: x, y: box.minY, width: finalW, height: finalH)
        return ResolvedTextLayout(
            text: rawText,
            fontFamily: fontFamily,
            fontSize: fontSize,
            lineHeight: lineHeight,
            colorHex: colorHex,
            opacity: opacity,
            textAlign: align,
            contentRect: rect,
            maxWidth: wrapWidth,
            angle: element.angle,
            rotationCenter: CGPoint(x: rect.midX, y: rect.midY),
            drawsBackgroundPill: false
        )
    }

    /// Computes the midpoint along an arrow/line's rendered path (straight or curved spline).
    static func polylineMidpoint(of element: ExcalidrawElement) -> CGPoint {
        ElementGeometry.linearArcMidpoint(of: element)
    }

    private static func measureText(
        _ text: String,
        fontFamily: Int,
        fontSize: Double,
        lineHeight: Double,
        textAlign: String,
        maxWidth: Double?
    ) -> CGSize {
        let color = ColorParser.cgColor(from: SIMD4<Float>(0, 0, 0, 1))
        let attr = ExcalidrawTypography.attributedString(
            text: text,
            fontFamily: fontFamily,
            fontSize: CGFloat(fontSize),
            color: color,
            textAlign: textAlign,
            lineHeightMultiplier: CGFloat(lineHeight)
        )
        return ExcalidrawTypography.measure(
            attributedString: attr,
            maxWidth: maxWidth.map { CGFloat($0) }
        )
    }
}
