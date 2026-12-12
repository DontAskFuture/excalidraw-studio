import CoreGraphics
import CoreText
import ExcalidrawCore
import Foundation
import ImageIO
import simd

/// Pure `CoreGraphics` + `CoreText` offscreen rasterizer and standalone SVG exporter for Excalidraw scenes.
///
/// Works identically on iOS 17+ (Share Sheet PNG/SVG export) and headless macOS CI without requiring a GPU
/// or UIKit/AppKit.
public enum CanvasSnapshotRenderer {

    // MARK: - CoreGraphics Offscreen Rasterization (CGImage & PNG)

    /// Renders an `ExcalidrawDocument` (or an optional scene-space `cropRect`) into an sRGB `CGImage`
    /// using `CoreGraphics` + `CoreText`.
    public static func renderCGImage(
        document: ExcalidrawDocument,
        scale: CGFloat = 2.0,
        padding: CGFloat = 32.0,
        maxDimension: CGFloat = 4096.0,
        darkMode: Bool = false,
        cropRect: CGRect? = nil
    ) -> CGImage? {
        let active = document.activeElements
        let contentBounds: CGRect
        if let cropRect, !cropRect.isNull, !cropRect.isEmpty {
            contentBounds = cropRect.standardized
        } else {
            contentBounds = ElementGeometry.sceneBounds(of: active)
                ?? CGRect(x: 0, y: 0, width: 400, height: 240)
        }

        let safePad = max(padding, 0)
        let viewRect = CGRect(
            x: contentBounds.minX - safePad,
            y: contentBounds.minY - safePad,
            width: max(contentBounds.width + safePad * 2.0, 64.0),
            height: max(contentBounds.height + safePad * 2.0, 64.0)
        )

        let clampedScale = min(
            max(scale, 1.0),
            min(maxDimension / max(viewRect.width, 1.0), maxDimension / max(viewRect.height, 1.0))
        )
        let pixelWidth = max(1, Int(ceil(viewRect.width * clampedScale)))
        let pixelHeight = max(1, Int(ceil(viewRect.height * clampedScale)))

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: pixelWidth * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            return nil
        }

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.interpolationQuality = .high

        // Top-left origin matching Excalidraw scene coordinates.
        ctx.translateBy(x: 0, y: CGFloat(pixelHeight))
        ctx.scaleBy(x: clampedScale, y: -clampedScale)
        ctx.translateBy(x: -viewRect.minX, y: -viewRect.minY)

        // 1. Background fill.
        let rawBgRGBA = ColorParser.parseRGBA(document.appState.viewBackgroundColor)
            ?? SIMD4<Float>(1, 1, 1, 1)
        let bgRGBA = darkMode ? ColorParser.applyDarkMode(rawBgRGBA) : rawBgRGBA
        ctx.setFillColor(ColorParser.cgColor(from: bgRGBA))
        ctx.fill(viewRect)

        // Lookup table for container-bound text labels.
        var elementsByID: [String: ExcalidrawElement] = [:]
        elementsByID.reserveCapacity(active.count)
        for el in active {
            elementsByID[el.id] = el
        }

        // 2. Render each active element in z-order.
        for element in active {
            switch element.type {
            case .text:
                drawTextElement(element, elementsByID: elementsByID, backgroundRGBA: bgRGBA, darkMode: darkMode, in: ctx)

            case .image:
                drawImageElement(element, files: document.files, in: ctx)

            default:
                let primitives = RoughGenerator.generate(for: element)
                for primitive in primitives {
                    drawSketchPrimitive(primitive, darkMode: darkMode, in: ctx)
                }

                if element.type == .frame,
                   let name = element.name,
                   !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    drawFrameTitle(name, frameElement: element, darkMode: darkMode, in: ctx)
                }
            }
        }

        return ctx.makeImage()
    }

    /// Renders an `ExcalidrawDocument` (or optional scene-space `cropRect`) directly to PNG-encoded `Data`.
    public static func renderPNG(
        document: ExcalidrawDocument,
        scale: CGFloat = 2.0,
        padding: CGFloat = 32.0,
        maxDimension: CGFloat = 4096.0,
        darkMode: Bool = false,
        cropRect: CGRect? = nil
    ) -> Data? {
        guard let cgImage = renderCGImage(
            document: document,
            scale: scale,
            padding: padding,
            maxDimension: maxDimension,
            darkMode: darkMode,
            cropRect: cropRect
        ) else {
            return nil
        }
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutableData as CFMutableData,
            "public.png" as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            return nil
        }
        return mutableData as Data
    }

    // MARK: - Standalone SVG XML Export

    /// Exports an `ExcalidrawDocument` to self-contained standalone SVG XML preserving hand-drawn
    /// sketchy paths, fills, arrowheads, variable-width freedraw ink, embedded images, and text labels.
    public static func renderSVG(
        document: ExcalidrawDocument,
        padding: CGFloat = 32.0,
        darkMode: Bool = false
    ) -> String {
        let active = document.activeElements
        let contentBounds = ElementGeometry.sceneBounds(of: active)
            ?? CGRect(x: 0, y: 0, width: 400, height: 240)

        let safePad = max(padding, 0)
        let vx = Double(contentBounds.minX - safePad)
        let vy = Double(contentBounds.minY - safePad)
        let vw = max(Double(contentBounds.width + safePad * 2.0), 64.0)
        let vh = max(Double(contentBounds.height + safePad * 2.0), 64.0)

        let rawBgColor = document.appState.viewBackgroundColor.isEmpty
            ? "#ffffff"
            : document.appState.viewBackgroundColor
        let bgColor = darkMode ? ColorParser.darkModeHex(rawBgColor) : rawBgColor

        var elementsByID: [String: ExcalidrawElement] = [:]
        elementsByID.reserveCapacity(active.count)
        for el in active {
            elementsByID[el.id] = el
        }

        var svg = ""
        svg.reserveCapacity(4096)
        svg += "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        svg += "<svg xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink=\"http://www.w3.org/1999/xlink\" "
        svg += "viewBox=\"\(fmt(vx)) \(fmt(vy)) \(fmt(vw)) \(fmt(vh))\" "
        svg += "width=\"\(Int(vw.rounded()))\" height=\"\(Int(vh.rounded()))\">\n"
        svg += "  <rect x=\"\(fmt(vx))\" y=\"\(fmt(vy))\" width=\"\(fmt(vw))\" height=\"\(fmt(vh))\" fill=\"\(escapeXML(bgColor))\" />\n"

        for element in active {
            switch element.type {
            case .text:
                appendSVGText(element, elementsByID: elementsByID, backgroundColor: bgColor, darkMode: darkMode, into: &svg)

            case .image:
                appendSVGImage(element, files: document.files, into: &svg)

            default:
                let primitives = RoughGenerator.generate(for: element)
                if !primitives.isEmpty {
                    svg += "  <g data-element-id=\"\(escapeXML(element.id))\">\n"
                    for primitive in primitives {
                        appendSVGPrimitive(primitive, darkMode: darkMode, into: &svg)
                    }
                    svg += "  </g>\n"
                }

                if element.type == .frame,
                   let name = element.name,
                   !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let box = ElementGeometry.boundingBox(of: element)
                    let op = clampOpacity(element.opacity)
                    let titleColor = darkMode ? ColorParser.darkModeHex(element.strokeColor) : element.strokeColor
                    svg += "  <text x=\"\(fmt(Double(box.minX) + 6.0))\" y=\"\(fmt(Double(box.minY) - 6.0))\" "
                    svg += "fill=\"\(escapeXML(titleColor))\" "
                    svg += "font-family=\"\(ExcalidrawTypography.svgFontFamily(family: 2))\" "
                    svg += "font-size=\"13\" font-weight=\"600\" opacity=\"\(fmt(op))\">\(escapeXML(name))</text>\n"
                }
            }
        }

        svg += "</svg>\n"
        return svg
    }

    // MARK: - CoreGraphics Drawing Primitives

    private static func resolvedCGColor(_ raw: String?, opacityPercent: Double, darkMode: Bool) -> CGColor? {
        guard let base = ColorParser.parseRGBA(raw) else { return nil }
        let adjusted = darkMode ? ColorParser.applyDarkMode(base) : base
        let opacityScale = Float(min(max(opacityPercent / 100.0, 0.0), 1.0))
        let scaled = SIMD4<Float>(adjusted.x, adjusted.y, adjusted.z, adjusted.w * opacityScale)
        if scaled.w <= 0.0001 { return nil }
        return ColorParser.cgColor(from: scaled)
    }

    private static func drawSketchPrimitive(_ primitive: SketchPrimitive, darkMode: Bool, in ctx: CGContext) {
        switch primitive {
        case let .fillPolygon(points, color, opacity):
            guard points.count >= 3, let cgColor = resolvedCGColor(color, opacityPercent: opacity, darkMode: darkMode) else {
                return
            }
            ctx.saveGState()
            ctx.setFillColor(cgColor)
            ctx.beginPath()
            ctx.move(to: points[0].cgPoint)
            for p in points.dropFirst() {
                ctx.addLine(to: p.cgPoint)
            }
            ctx.closePath()
            ctx.fillPath()
            ctx.restoreGState()

        case let .strokePolyline(points, closed, color, strokeWidth, strokeStyle, opacity):
            guard !points.isEmpty, let cgColor = resolvedCGColor(color, opacityPercent: opacity, darkMode: darkMode) else {
                return
            }
            ctx.saveGState()
            let width = CGFloat(max(strokeWidth, 0.5))
            if points.count == 1 {
                ctx.setFillColor(cgColor)
                let r = width * 0.5
                let pt = points[0].cgPoint
                ctx.fillEllipse(in: CGRect(x: pt.x - r, y: pt.y - r, width: width, height: width))
                ctx.restoreGState()
                return
            }

            ctx.setStrokeColor(cgColor)
            ctx.setLineWidth(width)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            switch strokeStyle.lowercased() {
            case "dashed":
                ctx.setLineDash(phase: 0, lengths: [max(8.0, width * 4.0), max(6.0, width * 3.0)])
            case "dotted":
                ctx.setLineDash(phase: 0, lengths: [max(1.0, width * 0.5), max(5.0, width * 2.75)])
            default:
                break
            }

            ctx.beginPath()
            ctx.move(to: points[0].cgPoint)
            for p in points.dropFirst() {
                ctx.addLine(to: p.cgPoint)
            }
            if closed {
                ctx.closePath()
            }
            ctx.strokePath()
            ctx.restoreGState()

        case let .variableWidthStroke(samples, color, opacity):
            guard !samples.isEmpty, let cgColor = resolvedCGColor(color, opacityPercent: opacity, darkMode: darkMode) else {
                return
            }
            let outline = variableWidthOutline(samples: samples)
            guard outline.count >= 3 else {
                if let first = samples.first {
                    ctx.saveGState()
                    ctx.setFillColor(cgColor)
                    let r = CGFloat(max(first.width * 0.5, 0.5))
                    ctx.fillEllipse(in: CGRect(x: CGFloat(first.point.x) - r, y: CGFloat(first.point.y) - r, width: r * 2, height: r * 2))
                    ctx.restoreGState()
                }
                return
            }

            ctx.saveGState()
            ctx.setFillColor(cgColor)
            ctx.beginPath()
            ctx.move(to: outline[0])
            for pt in outline.dropFirst() {
                ctx.addLine(to: pt)
            }
            ctx.closePath()
            ctx.fillPath()
            ctx.restoreGState()
        }
    }

    private static func drawTextElement(
        _ element: ExcalidrawElement,
        elementsByID: [String: ExcalidrawElement],
        backgroundRGBA: SIMD4<Float>,
        darkMode: Bool,
        in ctx: CGContext
    ) {
        guard let layout = Tessellator.resolveTextLayout(for: element, elementsByID: elementsByID) else {
            return
        }
        let rawRGBA = ColorParser.parseRGBA(layout.colorHex, opacityPercent: layout.opacity)
        let rgba = darkMode ? ColorParser.applyDarkMode(rawRGBA) : rawRGBA
        guard rgba.w > 0.0001 else { return }

        ctx.saveGState()
        if abs(layout.angle) > 1e-6 {
            ctx.translateBy(x: layout.rotationCenter.x, y: layout.rotationCenter.y)
            ctx.rotate(by: CGFloat(layout.angle))
            ctx.translateBy(x: -layout.rotationCenter.x, y: -layout.rotationCenter.y)
        }

        if layout.drawsBackgroundPill {
            let pillRect = layout.contentRect.insetBy(dx: -5, dy: -3)
            let pillRGBA = SIMD4<Float>(backgroundRGBA.x, backgroundRGBA.y, backgroundRGBA.z, 0.92)
            ctx.setFillColor(ColorParser.cgColor(from: pillRGBA))
            let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
            ctx.addPath(pillPath)
            ctx.fillPath()
        }

        let attr = ExcalidrawTypography.attributedString(
            text: layout.text,
            fontFamily: layout.fontFamily,
            fontSize: CGFloat(layout.fontSize),
            color: ColorParser.cgColor(from: rgba),
            textAlign: layout.textAlign,
            lineHeightMultiplier: CGFloat(layout.lineHeight)
        )
        let paddedRect = layout.contentRect.insetBy(dx: -2, dy: -2)
        ExcalidrawTypography.drawAttributedText(attr, in: ctx, rect: paddedRect)
        ctx.restoreGState()
    }

    private static func drawFrameTitle(_ name: String, frameElement: ExcalidrawElement, darkMode: Bool, in ctx: CGContext) {
        let box = ElementGeometry.boundingBox(of: frameElement)
        let rawRGBA = ColorParser.parseRGBA(frameElement.strokeColor, opacityPercent: frameElement.opacity)
        let rgba = darkMode ? ColorParser.applyDarkMode(rawRGBA) : rawRGBA
        let attr = ExcalidrawTypography.attributedString(
            text: name,
            fontFamily: 2,
            fontSize: 13.0,
            color: ColorParser.cgColor(from: rgba),
            textAlign: "left"
        )
        let size = ExcalidrawTypography.measure(attributedString: attr, maxWidth: nil)
        let rect = CGRect(x: box.minX + 6.0, y: box.minY - size.height - 4.0, width: size.width + 4.0, height: size.height + 2.0)
        ExcalidrawTypography.drawAttributedText(attr, in: ctx, rect: rect)
    }

    private static func drawImageElement(
        _ element: ExcalidrawElement,
        files: [String: ExcalidrawBinaryFile],
        in ctx: CGContext
    ) {
        guard let fileId = element.fileId,
              let file = files[fileId],
              let data = TextTextureCache.decodeDataURL(file.dataURL),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return
        }
        let box = ElementGeometry.boundingBox(of: element)
        guard box.width > 0.5, box.height > 0.5 else { return }

        ctx.saveGState()
        ctx.setAlpha(CGFloat(clampOpacity(element.opacity)))
        if abs(element.angle) > 1e-6 {
            ctx.translateBy(x: box.midX, y: box.midY)
            ctx.rotate(by: CGFloat(element.angle))
            ctx.translateBy(x: -box.midX, y: -box.midY)
        }
        // Unflip Y locally so CGContext.draw renders the image right-side up in our Y-down canvas.
        ctx.translateBy(x: box.minX, y: box.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(cgImage, in: CGRect(origin: .zero, size: box.size))
        ctx.restoreGState()
    }

    // MARK: - SVG Helpers

    private static func appendSVGPrimitive(_ primitive: SketchPrimitive, darkMode: Bool, into svg: inout String) {
        switch primitive {
        case let .fillPolygon(points, color, opacity):
            guard points.count >= 3, !ColorParser.isTransparent(color) else { return }
            let d = svgPathData(points: points, closed: true)
            let op = clampOpacity(opacity)
            let outColor = darkMode ? ColorParser.darkModeHex(color) : color
            svg += "    <path d=\"\(d)\" fill=\"\(escapeXML(outColor))\" stroke=\"none\" opacity=\"\(fmt(op))\" />\n"

        case let .strokePolyline(points, closed, color, strokeWidth, strokeStyle, opacity):
            guard !points.isEmpty, !ColorParser.isTransparent(color) else { return }
            let op = clampOpacity(opacity)
            let sw = max(strokeWidth, 0.5)
            let outColor = darkMode ? ColorParser.darkModeHex(color) : color
            if points.count == 1 {
                svg += "    <circle cx=\"\(fmt(points[0].x))\" cy=\"\(fmt(points[0].y))\" r=\"\(fmt(sw * 0.5))\" "
                svg += "fill=\"\(escapeXML(outColor))\" opacity=\"\(fmt(op))\" />\n"
                return
            }
            let d = svgPathData(points: points, closed: closed)
            let dashAttr: String
            switch strokeStyle.lowercased() {
            case "dashed":
                dashAttr = " stroke-dasharray=\"\(fmt(max(8.0, sw * 4.0))),\(fmt(max(6.0, sw * 3.0)))\""
            case "dotted":
                dashAttr = " stroke-dasharray=\"\(fmt(max(1.0, sw * 0.5))),\(fmt(max(5.0, sw * 2.75)))\""
            default:
                dashAttr = ""
            }
            svg += "    <path d=\"\(d)\" fill=\"none\" stroke=\"\(escapeXML(outColor))\" stroke-width=\"\(fmt(sw))\" "
            svg += "stroke-linecap=\"round\" stroke-linejoin=\"round\"\(dashAttr) opacity=\"\(fmt(op))\" />\n"

        case let .variableWidthStroke(samples, color, opacity):
            guard !samples.isEmpty, !ColorParser.isTransparent(color) else { return }
            let op = clampOpacity(opacity)
            let outColor = darkMode ? ColorParser.darkModeHex(color) : color
            let outline = variableWidthOutline(samples: samples)
            guard outline.count >= 3 else {
                if let first = samples.first {
                    svg += "    <circle cx=\"\(fmt(first.point.x))\" cy=\"\(fmt(first.point.y))\" r=\"\(fmt(max(first.width * 0.5, 0.5)))\" "
                    svg += "fill=\"\(escapeXML(outColor))\" opacity=\"\(fmt(op))\" />\n"
                }
                return
            }
            let pts = outline.map { SketchPoint(x: Double($0.x), y: Double($0.y)) }
            let d = svgPathData(points: pts, closed: true)
            svg += "    <path d=\"\(d)\" fill=\"\(escapeXML(outColor))\" stroke=\"none\" opacity=\"\(fmt(op))\" />\n"
        }
    }

    private static func appendSVGText(
        _ element: ExcalidrawElement,
        elementsByID: [String: ExcalidrawElement],
        backgroundColor: String,
        darkMode: Bool,
        into svg: inout String
    ) {
        guard let layout = Tessellator.resolveTextLayout(for: element, elementsByID: elementsByID) else {
            return
        }
        let op = clampOpacity(layout.opacity)
        let textColor = darkMode ? ColorParser.darkModeHex(layout.colorHex) : layout.colorHex
        let transformAttr: String
        if abs(layout.angle) > 1e-6 {
            let deg = layout.angle * 180.0 / Double.pi
            transformAttr = " transform=\"rotate(\(fmt(deg)) \(fmt(Double(layout.rotationCenter.x))) \(fmt(Double(layout.rotationCenter.y))))\""
        } else {
            transformAttr = ""
        }

        if layout.drawsBackgroundPill {
            let pill = layout.contentRect.insetBy(dx: -5, dy: -3)
            svg += "  <rect x=\"\(fmt(Double(pill.minX)))\" y=\"\(fmt(Double(pill.minY)))\" "
            svg += "width=\"\(fmt(Double(pill.width)))\" height=\"\(fmt(Double(pill.height)))\" "
            svg += "rx=\"4\" fill=\"\(escapeXML(backgroundColor))\" opacity=\"0.92\"\(transformAttr) />\n"
        }

        let lines = layout.text.components(separatedBy: "\n")
        let lineH = layout.fontSize * layout.lineHeight
        let anchor: String
        let tx: Double
        switch layout.textAlign.lowercased() {
        case "center":
            anchor = "middle"
            tx = Double(layout.contentRect.midX)
        case "right":
            anchor = "end"
            tx = Double(layout.contentRect.maxX)
        default:
            anchor = "start"
            tx = Double(layout.contentRect.minX)
        }

        let totalH = Double(lines.count) * lineH
        let firstBaselineY = Double(layout.contentRect.midY) - totalH * 0.5 + layout.fontSize * 0.85

        svg += "  <text x=\"\(fmt(tx))\" y=\"\(fmt(firstBaselineY))\" "
        svg += "fill=\"\(escapeXML(textColor))\" "
        svg += "font-family=\"\(ExcalidrawTypography.svgFontFamily(family: layout.fontFamily))\" "
        svg += "font-size=\"\(fmt(layout.fontSize))\" text-anchor=\"\(anchor)\" "
        svg += "opacity=\"\(fmt(op))\"\(transformAttr)>"

        for (index, line) in lines.enumerated() {
            if index == 0 {
                svg += escapeXML(line)
            } else {
                svg += "<tspan x=\"\(fmt(tx))\" dy=\"\(fmt(lineH))\">\(escapeXML(line))</tspan>"
            }
        }
        svg += "</text>\n"
    }

    private static func appendSVGImage(
        _ element: ExcalidrawElement,
        files: [String: ExcalidrawBinaryFile],
        into svg: inout String
    ) {
        guard let fileId = element.fileId, let file = files[fileId], !file.dataURL.isEmpty else {
            return
        }
        let box = ElementGeometry.boundingBox(of: element)
        let op = clampOpacity(element.opacity)
        let transformAttr: String
        if abs(element.angle) > 1e-6 {
            let deg = element.angle * 180.0 / Double.pi
            transformAttr = " transform=\"rotate(\(fmt(deg)) \(fmt(Double(box.midX))) \(fmt(Double(box.midY))))\""
        } else {
            transformAttr = ""
        }
        svg += "  <image x=\"\(fmt(Double(box.minX)))\" y=\"\(fmt(Double(box.minY)))\" "
        svg += "width=\"\(fmt(Double(box.width)))\" height=\"\(fmt(Double(box.height)))\" "
        svg += "href=\"\(escapeXML(file.dataURL))\" opacity=\"\(fmt(op))\"\(transformAttr) />\n"
    }

    /// Builds a closed left/right contour polygon with smooth semicircular caps for variable-width freedraw ink.
    private static func variableWidthOutline(samples: [PressureSample]) -> [CGPoint] {
        var pts: [SIMD2<Double>] = []
        var halfWidths: [Double] = []
        pts.reserveCapacity(samples.count)
        halfWidths.reserveCapacity(samples.count)

        for s in samples {
            guard s.point.x.isFinite && s.point.y.isFinite else { continue }
            let p = SIMD2<Double>(s.point.x, s.point.y)
            let hw = max((s.width.isFinite ? s.width : 2.0) * 0.5, 0.3)
            if let prev = pts.last, simd_distance(prev, p) < 0.05 {
                halfWidths[halfWidths.count - 1] = max(halfWidths[halfWidths.count - 1], hw)
                continue
            }
            pts.append(p)
            halfWidths.append(hw)
        }
        guard pts.count >= 2 else { return [] }

        let n = pts.count
        var tangents = [SIMD2<Double>](repeating: SIMD2<Double>(1, 0), count: n)
        var leftEdge: [CGPoint] = []
        var rightEdge: [CGPoint] = []
        leftEdge.reserveCapacity(n + 8)
        rightEdge.reserveCapacity(n + 8)

        for i in 0..<n {
            let t: SIMD2<Double>
            if i == 0 {
                t = normalize2D(pts[1] - pts[0], fallback: SIMD2<Double>(1, 0))
            } else if i == n - 1 {
                t = normalize2D(pts[n - 1] - pts[n - 2], fallback: tangents[n - 2])
            } else {
                let d0 = normalize2D(pts[i] - pts[i - 1], fallback: SIMD2<Double>(1, 0))
                let d1 = normalize2D(pts[i + 1] - pts[i], fallback: d0)
                t = normalize2D(d0 + d1, fallback: d1)
            }
            tangents[i] = t
            let normal = SIMD2<Double>(-t.y, t.x)
            let hw = halfWidths[i]
            let l = pts[i] + normal * hw
            let r = pts[i] - normal * hw
            leftEdge.append(CGPoint(x: l.x, y: l.y))
            rightEdge.append(CGPoint(x: r.x, y: r.y))
        }

        // Assemble closed contour: leftEdge -> end cap -> reversed rightEdge -> start cap.
        var contour: [CGPoint] = []
        contour.reserveCapacity(n * 2 + 12)
        contour.append(contentsOf: leftEdge)

        // End semicircular cap
        let endCenter = pts[n - 1]
        let endR = halfWidths[n - 1]
        let endAngle = atan2(tangents[n - 1].y, tangents[n - 1].x)
        let capSteps = 6
        for k in 1..<capSteps {
            let a = endAngle + Double.pi * 0.5 - (Double(k) / Double(capSteps)) * Double.pi
            contour.append(CGPoint(x: endCenter.x + cos(a) * endR, y: endCenter.y + sin(a) * endR))
        }

        contour.append(contentsOf: rightEdge.reversed())

        // Start semicircular cap
        let startCenter = pts[0]
        let startR = halfWidths[0]
        let startAngle = atan2(-tangents[0].y, -tangents[0].x)
        for k in 1..<capSteps {
            let a = startAngle + Double.pi * 0.5 - (Double(k) / Double(capSteps)) * Double.pi
            contour.append(CGPoint(x: startCenter.x + cos(a) * startR, y: startCenter.y + sin(a) * startR))
        }

        return contour
    }

    private static func normalize2D(_ v: SIMD2<Double>, fallback: SIMD2<Double>) -> SIMD2<Double> {
        let len = simd_length(v)
        guard len > 1e-6 && len.isFinite else { return fallback }
        return v / len
    }

    private static func svgPathData(points: [SketchPoint], closed: Bool) -> String {
        guard let first = points.first else { return "" }
        var d = "M \(fmt(first.x)) \(fmt(first.y))"
        for pt in points.dropFirst() {
            d += " L \(fmt(pt.x)) \(fmt(pt.y))"
        }
        if closed {
            d += " Z"
        }
        return d
    }

    private static func clampOpacity(_ opacityPercent: Double) -> Double {
        min(max(opacityPercent / 100.0, 0.0), 1.0)
    }

    private static func fmt(_ value: Double) -> String {
        if !value.isFinite { return "0" }
        return String(format: "%.2f", value)
    }

    private static func escapeXML(_ input: String) -> String {
        var out = ""
        out.reserveCapacity(input.count)
        for ch in input {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&apos;"
            default: out.append(ch)
            }
        }
        return out
    }
}
