import CoreGraphics
import CoreText
import ExcalidrawCore
import Foundation
import simd

/// Split GPU-ready vertex output for a single element or overlay pass.
public struct TessellatedMesh: Sendable, Equatable {
    /// Triangles rendered with the solid fill pipeline (`fillVertex` / `fillFragment`).
    public var fillVertices: [CanvasVertex]
    /// Triangles rendered with the anti-aliased stroke pipeline (`strokeVertex` / `strokeFragment`).
    public var strokeVertices: [CanvasVertex]

    public init(fillVertices: [CanvasVertex] = [], strokeVertices: [CanvasVertex] = []) {
        self.fillVertices = fillVertices
        self.strokeVertices = strokeVertices
    }

    public var isEmpty: Bool {
        fillVertices.isEmpty && strokeVertices.isEmpty
    }

    public var totalVertexCount: Int {
        fillVertices.count + strokeVertices.count
    }

    public mutating func append(_ other: TessellatedMesh) {
        fillVertices.append(contentsOf: other.fillVertices)
        strokeVertices.append(contentsOf: other.strokeVertices)
    }
}

/// Identifies the 8 resize handles plus rotation handle on a selected element's bounding box.
public enum SelectionHandleKind: String, Sendable, CaseIterable {
    case topLeft
    case top
    case topRight
    case right
    case bottomRight
    case bottom
    case bottomLeft
    case left
    case rotation
}

/// Pure-Swift CPU tessellator converting polygons, polylines, variable-width Apple Pencil
/// freedraw pressure strokes, arrowheads, and selection UI overlays into GPU `CanvasVertex` buffers.
///
/// Designed to run cleanly without a Metal GPU so all tessellation algorithms are deterministically
/// unit-testable on headless CI.
public enum Tessellator {

    // MARK: - Polygon Triangulation (Ear-Clipping)

    /// Triangulates an arbitrary simple 2D polygon (convex or concave) into solid-fill triangles.
    ///
    /// - Filters NaN/Inf points and duplicate consecutive vertices.
    /// - Automatically normalizes winding order (CCW in standard math coordinates) before ear-clipping.
    /// - Falls back gracefully to a safe triangle fan if the polygon is slightly self-intersecting.
    public static func triangulatePolygon(
        _ rawPoints: [SIMD2<Float>],
        color: SIMD4<Float>
    ) -> [CanvasVertex] {
        let points = sanitizeClosedPolygon(rawPoints)
        let n = points.count
        guard n >= 3 else { return [] }

        if n == 3 {
            return makeTriangle(points[0], points[1], points[2], color: color)
        }

        // Compute signed area (positive => CCW in math coords).
        let signedArea = polygonSignedArea(points)
        let ring = signedArea < 0 ? Array(points.reversed()) : points

        // Fast path: check if polygon is strictly convex for O(n) fan triangulation.
        if isConvexCCW(ring) {
            var out: [CanvasVertex] = []
            out.reserveCapacity((n - 2) * 3)
            let p0 = ring[0]
            for i in 1..<(n - 1) {
                out.append(CanvasVertex(position: p0, color: color, flags: CanvasVertex.Flags.fill.rawValue))
                out.append(CanvasVertex(position: ring[i], color: color, flags: CanvasVertex.Flags.fill.rawValue))
                out.append(CanvasVertex(position: ring[i + 1], color: color, flags: CanvasVertex.Flags.fill.rawValue))
            }
            return out
        }

        // General simple polygon: ear-clipping algorithm.
        var indices = Array(0..<ring.count)
        var vertices: [CanvasVertex] = []
        vertices.reserveCapacity((ring.count - 2) * 3)

        var guardIterations = ring.count * ring.count + 16
        while indices.count > 3 && guardIterations > 0 {
            guardIterations -= 1
            var earClipped = false
            let count = indices.count

            for i in 0..<count {
                let prevIdx = indices[(i + count - 1) % count]
                let currIdx = indices[i]
                let nextIdx = indices[(i + 1) % count]

                let a = ring[prevIdx]
                let b = ring[currIdx]
                let c = ring[nextIdx]

                // Ear must be a convex (left-turn) corner in CCW winding.
                let crossVal = cross2D(b - a, c - a)
                if crossVal <= 1e-6 {
                    continue
                }

                // Ensure no other polygon vertex lies strictly inside triangle (a, b, c).
                var containsOther = false
                for j in 0..<count {
                    let testIdx = indices[j]
                    if testIdx == prevIdx || testIdx == currIdx || testIdx == nextIdx {
                        continue
                    }
                    if pointInTriangle(ring[testIdx], a, b, c) {
                        containsOther = true
                        break
                    }
                }

                if !containsOther {
                    vertices.append(CanvasVertex(position: a, color: color, flags: CanvasVertex.Flags.fill.rawValue))
                    vertices.append(CanvasVertex(position: b, color: color, flags: CanvasVertex.Flags.fill.rawValue))
                    vertices.append(CanvasVertex(position: c, color: color, flags: CanvasVertex.Flags.fill.rawValue))
                    indices.remove(at: i)
                    earClipped = true
                    break
                }
            }

            if !earClipped {
                // Degenerate or slightly self-intersecting sketchy loop: clip the sharpest remaining corner safely.
                let prevIdx = indices[0]
                let currIdx = indices[1]
                let nextIdx = indices[2]
                vertices.append(CanvasVertex(position: ring[prevIdx], color: color, flags: CanvasVertex.Flags.fill.rawValue))
                vertices.append(CanvasVertex(position: ring[currIdx], color: color, flags: CanvasVertex.Flags.fill.rawValue))
                vertices.append(CanvasVertex(position: ring[nextIdx], color: color, flags: CanvasVertex.Flags.fill.rawValue))
                indices.remove(at: 1)
            }
        }

        if indices.count == 3 {
            vertices.append(CanvasVertex(position: ring[indices[0]], color: color, flags: CanvasVertex.Flags.fill.rawValue))
            vertices.append(CanvasVertex(position: ring[indices[1]], color: color, flags: CanvasVertex.Flags.fill.rawValue))
            vertices.append(CanvasVertex(position: ring[indices[2]], color: color, flags: CanvasVertex.Flags.fill.rawValue))
        }

        return vertices
    }

    /// Convenience helper creating a filled axis-aligned rectangle (2 triangles = 6 vertices).
    public static func tessellateFilledRect(
        _ rect: CGRect,
        color: SIMD4<Float>
    ) -> [CanvasVertex] {
        guard rect.width.isFinite, rect.height.isFinite, rect.width > 0, rect.height > 0 else {
            return []
        }
        let x0 = Float(rect.minX)
        let y0 = Float(rect.minY)
        let x1 = Float(rect.maxX)
        let y1 = Float(rect.maxY)
        let tl = SIMD2<Float>(x0, y0)
        let tr = SIMD2<Float>(x1, y0)
        let br = SIMD2<Float>(x1, y1)
        let bl = SIMD2<Float>(x0, y1)
        let f = CanvasVertex.Flags.fill.rawValue
        return [
            CanvasVertex(position: tl, color: color, flags: f),
            CanvasVertex(position: tr, color: color, flags: f),
            CanvasVertex(position: br, color: color, flags: f),
            CanvasVertex(position: tl, color: color, flags: f),
            CanvasVertex(position: br, color: color, flags: f),
            CanvasVertex(position: bl, color: color, flags: f),
        ]
    }

    /// Builds a 6-vertex textured quad in scene coordinates (supports optional rotation around quad center).
    public static func tessellateTexturedQuad(
        rect: CGRect,
        tintColor: SIMD4<Float> = SIMD4<Float>(1, 1, 1, 1),
        angle: Float = 0,
        flags: CanvasVertex.Flags = .texturedQuad
    ) -> [CanvasVertex] {
        guard rect.width.isFinite, rect.height.isFinite, rect.width > 0, rect.height > 0 else {
            return []
        }
        let cx = Float(rect.midX)
        let cy = Float(rect.midY)
        let center = SIMD2<Float>(cx, cy)

        let rawTL = SIMD2<Float>(Float(rect.minX), Float(rect.minY))
        let rawTR = SIMD2<Float>(Float(rect.maxX), Float(rect.minY))
        let rawBR = SIMD2<Float>(Float(rect.maxX), Float(rect.maxY))
        let rawBL = SIMD2<Float>(Float(rect.minX), Float(rect.maxY))

        let tl = rotatePoint(rawTL, around: center, angle: angle)
        let tr = rotatePoint(rawTR, around: center, angle: angle)
        let br = rotatePoint(rawBR, around: center, angle: angle)
        let bl = rotatePoint(rawBL, around: center, angle: angle)

        let f = flags.rawValue
        return [
            CanvasVertex(position: tl, color: tintColor, uv: SIMD2<Float>(0, 0), flags: f),
            CanvasVertex(position: tr, color: tintColor, uv: SIMD2<Float>(1, 0), flags: f),
            CanvasVertex(position: br, color: tintColor, uv: SIMD2<Float>(1, 1), flags: f),
            CanvasVertex(position: tl, color: tintColor, uv: SIMD2<Float>(0, 0), flags: f),
            CanvasVertex(position: br, color: tintColor, uv: SIMD2<Float>(1, 1), flags: f),
            CanvasVertex(position: bl, color: tintColor, uv: SIMD2<Float>(0, 1), flags: f),
        ]
    }

    // MARK: - Dash Subdivision

    /// Splits a polyline into dashed or dotted sub-polylines matching Excalidraw's `"dashed"` / `"dotted"` styles.
    public static func subdivideDashedPolyline(
        _ rawPoints: [SIMD2<Float>],
        strokeStyle: String,
        strokeWidth: Float,
        closed: Bool
    ) -> [[SIMD2<Float>]] {
        let style = strokeStyle.lowercased()
        let pattern: [Float]
        switch style {
        case "dashed":
            let dashLen = max(8.0, strokeWidth * 4.0)
            let gapLen = max(6.0, strokeWidth * 3.0)
            pattern = [dashLen, gapLen]
        case "dotted":
            let dotLen = max(1.0, strokeWidth * 0.5)
            let gapLen = max(5.0, strokeWidth * 2.75)
            pattern = [dotLen, gapLen]
        default:
            return [rawPoints]
        }

        let clean = sanitizePolyline(rawPoints)
        guard clean.count >= 2 else { return clean.isEmpty ? [] : [clean] }

        var pts = clean
        if closed, let first = pts.first, let last = pts.last, simd_distance(first, last) > 1e-4 {
            pts.append(first)
        }

        var result: [[SIMD2<Float>]] = []
        var currentDash: [SIMD2<Float>] = []
        var patternIndex = 0
        var isDrawing = true
        var remaining = pattern[0]

        for i in 0..<(pts.count - 1) {
            var segStart = pts[i]
            let segEnd = pts[i + 1]
            var segLen = simd_distance(segStart, segEnd)
            if segLen < 1e-5 { continue }

            let dir = (segEnd - segStart) / segLen
            if isDrawing && currentDash.isEmpty {
                currentDash.append(segStart)
            }

            while segLen > 1e-5 {
                if segLen <= remaining {
                    if isDrawing {
                        currentDash.append(segEnd)
                    }
                    remaining -= segLen
                    segLen = 0
                } else {
                    let splitPoint = segStart + dir * remaining
                    if isDrawing {
                        currentDash.append(splitPoint)
                        if currentDash.count >= 2 {
                            result.append(currentDash)
                        }
                        currentDash = []
                    }
                    segStart = splitPoint
                    segLen -= remaining
                    patternIndex = (patternIndex + 1) % pattern.count
                    isDrawing.toggle()
                    remaining = pattern[patternIndex]
                    if isDrawing {
                        currentDash = [segStart]
                    }
                }
            }
        }

        if isDrawing && currentDash.count >= 2 {
            result.append(currentDash)
        }
        return result
    }

    // MARK: - Constant-Width Extruded Stroke Ribbons (Miter / Bevel-Clamped + Round Caps/Joins)

    /// Tessellates a constant-width polyline into an anti-aliased stroke ribbon with miter/bevel-clamped
    /// joins and smooth round end caps.
    ///
    /// Produces zero overlapping triangles across consecutive segments so semi-transparent strokes
    /// (`opacity < 100`) render cleanly without double-blended joint artifacts.
    public static func tessellatePolyline(
        _ rawPoints: [SIMD2<Float>],
        width: Float,
        color: SIMD4<Float>,
        closed: Bool = false,
        miterLimit: Float = 3.0,
        capSegments: Int = 10
    ) -> [CanvasVertex] {
        let halfWidth = max(width * 0.5, 0.25)
        let pts = sanitizePolyline(rawPoints)
        guard !pts.isEmpty else { return [] }

        // Single point -> draw a smooth circular dot.
        if pts.count == 1 {
            return tessellateRoundDisc(
                center: pts[0],
                radius: halfWidth,
                color: color,
                segments: max(capSegments * 2, 12)
            )
        }

        // If closed and first == last, remove duplicate tail before closing loop.
        var loopPts = pts
        if closed, loopPts.count >= 3, simd_distance(loopPts[0], loopPts[loopPts.count - 1]) < 1e-4 {
            loopPts.removeLast()
        }
        if loopPts.count < 2 {
            return tessellateRoundDisc(center: loopPts[0], radius: halfWidth, color: color, segments: max(capSegments * 2, 12))
        }

        let isLoop = closed && loopPts.count >= 3
        let segCount = isLoop ? loopPts.count : (loopPts.count - 1)

        // Precompute segment unit directions and left-hand normals.
        var dirs = [SIMD2<Float>]()
        var normals = [SIMD2<Float>]()
        dirs.reserveCapacity(segCount)
        normals.reserveCapacity(segCount)

        for i in 0..<segCount {
            let p0 = loopPts[i]
            let p1 = loopPts[(i + 1) % loopPts.count]
            let delta = p1 - p0
            let len = simd_length(delta)
            let dir = len > 1e-6 ? (delta / len) : SIMD2<Float>(1, 0)
            let normal = SIMD2<Float>(-dir.y, dir.x)
            dirs.append(dir)
            normals.append(normal)
        }

        var vertices: [CanvasVertex] = []
        vertices.reserveCapacity(segCount * 12 + capSegments * 6)

        // Per-segment start and end outer edge positions (left = +normal, right = -normal).
        struct SegmentEnds {
            var startLeft: SIMD2<Float>
            var startRight: SIMD2<Float>
            var endLeft: SIMD2<Float>
            var endRight: SIMD2<Float>
            var startLeftNormal: SIMD2<Float>
            var startRightNormal: SIMD2<Float>
            var endLeftNormal: SIMD2<Float>
            var endRightNormal: SIMD2<Float>
        }

        var segments = [SegmentEnds]()
        segments.reserveCapacity(segCount)
        for i in 0..<segCount {
            let p0 = loopPts[i]
            let p1 = loopPts[(i + 1) % loopPts.count]
            let n = normals[i]
            segments.append(
                SegmentEnds(
                    startLeft: p0 + n * halfWidth,
                    startRight: p0 - n * halfWidth,
                    endLeft: p1 + n * halfWidth,
                    endRight: p1 - n * halfWidth,
                    startLeftNormal: n,
                    startRightNormal: -n,
                    endLeftNormal: n,
                    endRightNormal: -n
                )
            )
        }

        // Resolve joins between consecutive segments (miter when within miterLimit, else bevel + round outer wedge).
        let joinCount = isLoop ? segCount : (segCount - 1)
        for j in 0..<joinCount {
            let prevSeg = j
            let nextSeg = (j + 1) % segCount
            let vertexPos = loopPts[(j + 1) % loopPts.count]

            let d0 = dirs[prevSeg]
            let d1 = dirs[nextSeg]
            let n0 = normals[prevSeg]
            let n1 = normals[nextSeg]

            let dotDir = simd_dot(d0, d1)
            // Nearly collinear forward: average normals directly.
            if dotDir > 0.9995 {
                let avgN = safeNormalize(n0 + n1, fallback: n0)
                segments[prevSeg].endLeft = vertexPos + avgN * halfWidth
                segments[prevSeg].endRight = vertexPos - avgN * halfWidth
                segments[prevSeg].endLeftNormal = avgN
                segments[prevSeg].endRightNormal = -avgN
                segments[nextSeg].startLeft = vertexPos + avgN * halfWidth
                segments[nextSeg].startRight = vertexPos - avgN * halfWidth
                segments[nextSeg].startLeftNormal = avgN
                segments[nextSeg].startRightNormal = -avgN
                continue
            }

            let miterDir = safeNormalize(n0 + n1, fallback: n0)
            let denom = simd_dot(miterDir, n0)
            let miterScale = abs(denom) > 1e-4 ? (1.0 / denom) : (miterLimit + 1.0)

            let prevLen = simd_distance(loopPts[prevSeg], vertexPos)
            let nextLen = simd_distance(vertexPos, loopPts[(j + 2) % loopPts.count])
            let maxSafeMiterLen = min(prevLen, nextLen) * 0.95

            if abs(miterScale) <= miterLimit && abs(miterScale) * halfWidth <= maxSafeMiterLen && dotDir > -0.85 {
                // Clean miter join (shared edge vertices -> zero overlap!).
                let offset = miterDir * (halfWidth * miterScale)
                segments[prevSeg].endLeft = vertexPos + offset
                segments[prevSeg].endRight = vertexPos - offset
                segments[prevSeg].endLeftNormal = miterDir
                segments[prevSeg].endRightNormal = -miterDir
                segments[nextSeg].startLeft = vertexPos + offset
                segments[nextSeg].startRight = vertexPos - offset
                segments[nextSeg].startLeftNormal = miterDir
                segments[nextSeg].startRightNormal = -miterDir
            } else {
                // Bevel + smooth round outside wedge join so sharp corners don't spike!
                let turn = cross2D(d0, d1)
                if turn > 0 {
                    // Turning left: right side (-n0 -> -n1) is outside of corner.
                    appendArcWedge(
                        into: &vertices,
                        center: vertexPos,
                        fromNormal: -n0,
                        toNormal: -n1,
                        radius: halfWidth,
                        color: color,
                        segments: max(capSegments / 2, 4)
                    )
                } else {
                    // Turning right: left side (+n0 -> +n1) is outside of corner.
                    appendArcWedge(
                        into: &vertices,
                        center: vertexPos,
                        fromNormal: n0,
                        toNormal: n1,
                        radius: halfWidth,
                        color: color,
                        segments: max(capSegments / 2, 4)
                    )
                }
            }
        }

        // Emit segment quads.
        let ribbonFlag = CanvasVertex.Flags.strokeRibbon.rawValue
        for s in segments {
            let vSL = CanvasVertex(
                position: s.startLeft,
                color: color,
                uv: s.startLeftNormal,
                edgeDistance: 1.0,
                halfWidth: halfWidth,
                flags: ribbonFlag
            )
            let vSR = CanvasVertex(
                position: s.startRight,
                color: color,
                uv: s.startRightNormal,
                edgeDistance: -1.0,
                halfWidth: halfWidth,
                flags: ribbonFlag
            )
            let vEL = CanvasVertex(
                position: s.endLeft,
                color: color,
                uv: s.endLeftNormal,
                edgeDistance: 1.0,
                halfWidth: halfWidth,
                flags: ribbonFlag
            )
            let vER = CanvasVertex(
                position: s.endRight,
                color: color,
                uv: s.endRightNormal,
                edgeDistance: -1.0,
                halfWidth: halfWidth,
                flags: ribbonFlag
            )

            vertices.append(vSL)
            vertices.append(vSR)
            vertices.append(vER)
            vertices.append(vSL)
            vertices.append(vER)
            vertices.append(vEL)
        }

        // Non-overlapping semicircular end caps for open polylines.
        if !isLoop {
            // Start cap extends backward (-dirs[0]), sweeping from +n0 to -n0 through -d0.
            appendSemiCircleCap(
                into: &vertices,
                center: loopPts[0],
                outwardDir: -dirs[0],
                radius: halfWidth,
                color: color,
                segments: capSegments
            )
            // End cap extends forward (+dirs.last), sweeping from -nLast to +nLast through +dLast.
            appendSemiCircleCap(
                into: &vertices,
                center: loopPts[loopPts.count - 1],
                outwardDir: dirs[segCount - 1],
                radius: halfWidth,
                color: color,
                segments: capSegments
            )
        }

        return vertices
    }

    // MARK: - Variable-Width Apple Pencil Pressure-Sensitive Freedraw Ribbon

    /// Tessellates an Apple Pencil / freedraw point stream with per-point half-widths into a smooth,
    /// anti-aliased variable-width ribbon with round start and end caps.
    public static func tessellateFreedrawRibbon(
        points rawPoints: [SIMD2<Float>],
        halfWidths rawHalfWidths: [Float],
        color: SIMD4<Float>,
        capSegments: Int = 10
    ) -> [CanvasVertex] {
        guard !rawPoints.isEmpty else { return [] }

        // Pair points with sanitized widths and filter NaN/duplicate consecutive points.
        var pts: [SIMD2<Float>] = []
        var widths: [Float] = []
        pts.reserveCapacity(rawPoints.count)
        widths.reserveCapacity(rawPoints.count)

        let defaultHW: Float = rawHalfWidths.first.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 1.5
        for i in 0..<rawPoints.count {
            let p = rawPoints[i]
            guard p.x.isFinite && p.y.isFinite else { continue }
            let rawW = i < rawHalfWidths.count ? rawHalfWidths[i] : defaultHW
            let hw = max(rawW.isFinite ? rawW : defaultHW, 0.25)

            if let prev = pts.last, simd_distance(prev, p) < 0.05 {
                // Keep the thicker half-width when points collapse onto each other.
                widths[widths.count - 1] = max(widths[widths.count - 1], hw)
                continue
            }
            pts.append(p)
            widths.append(hw)
        }

        guard !pts.isEmpty else { return [] }

        if pts.count == 1 {
            return tessellateRoundDisc(
                center: pts[0],
                radius: widths[0],
                color: color,
                segments: max(capSegments * 2, 12)
            )
        }

        // Compute smoothed unit tangent & left-hand normal at each vertex.
        let n = pts.count
        var tangents = [SIMD2<Float>](repeating: SIMD2<Float>(1, 0), count: n)
        var normals = [SIMD2<Float>](repeating: SIMD2<Float>(0, 1), count: n)

        for i in 0..<n {
            let t: SIMD2<Float>
            if i == 0 {
                t = safeNormalize(pts[1] - pts[0], fallback: SIMD2<Float>(1, 0))
            } else if i == n - 1 {
                t = safeNormalize(pts[n - 1] - pts[n - 2], fallback: tangents[n - 2])
            } else {
                let dPrev = safeNormalize(pts[i] - pts[i - 1], fallback: SIMD2<Float>(1, 0))
                let dNext = safeNormalize(pts[i + 1] - pts[i], fallback: dPrev)
                let avg = dPrev + dNext
                if simd_length(avg) < 1e-4 {
                    t = dNext
                } else {
                    t = simd_normalize(avg)
                }
            }
            tangents[i] = t
            normals[i] = SIMD2<Float>(-t.y, t.x)
        }

        var vertices: [CanvasVertex] = []
        vertices.reserveCapacity((n - 1) * 6 + capSegments * 6)

        let ribbonFlag = CanvasVertex.Flags.strokeRibbon.rawValue
        for i in 0..<(n - 1) {
            let p0 = pts[i]
            let p1 = pts[i + 1]
            let n0 = normals[i]
            let n1 = normals[i + 1]
            let hw0 = widths[i]
            let hw1 = widths[i + 1]

            let v0L = CanvasVertex(
                position: p0 + n0 * hw0,
                color: color,
                uv: n0,
                edgeDistance: 1.0,
                halfWidth: hw0,
                flags: ribbonFlag
            )
            let v0R = CanvasVertex(
                position: p0 - n0 * hw0,
                color: color,
                uv: -n0,
                edgeDistance: -1.0,
                halfWidth: hw0,
                flags: ribbonFlag
            )
            let v1L = CanvasVertex(
                position: p1 + n1 * hw1,
                color: color,
                uv: n1,
                edgeDistance: 1.0,
                halfWidth: hw1,
                flags: ribbonFlag
            )
            let v1R = CanvasVertex(
                position: p1 - n1 * hw1,
                color: color,
                uv: -n1,
                edgeDistance: -1.0,
                halfWidth: hw1,
                flags: ribbonFlag
            )

            vertices.append(v0L)
            vertices.append(v0R)
            vertices.append(v1R)
            vertices.append(v0L)
            vertices.append(v1R)
            vertices.append(v1L)
        }

        // Smooth semicircular caps at stroke start and end using local pressure half-widths.
        appendSemiCircleCap(
            into: &vertices,
            center: pts[0],
            outwardDir: -tangents[0],
            radius: widths[0],
            color: color,
            segments: capSegments
        )
        appendSemiCircleCap(
            into: &vertices,
            center: pts[n - 1],
            outwardDir: tangents[n - 1],
            radius: widths[n - 1],
            color: color,
            segments: capSegments
        )

        return vertices
    }

    /// Incrementally tessellates a single newly-arrived freedraw segment (`O(1)` per input sample)
    /// with round caps so live macOS sketching never re-tessellates the entire stroke from sample 0.
    public static func tessellateIncrementalFreedrawSegment(
        from p0: SIMD2<Float>,
        to p1: SIMD2<Float>,
        startHalfWidth hw0: Float,
        endHalfWidth hw1: Float,
        color: SIMD4<Float>,
        includeStartCap: Bool,
        capSegments: Int = 8
    ) -> [CanvasVertex] {
        let safeHW0 = max(hw0.isFinite ? hw0 : 1.5, 0.25)
        let safeHW1 = max(hw1.isFinite ? hw1 : 1.5, 0.25)
        let dist = simd_distance(p0, p1)
        if dist < 0.05 {
            return includeStartCap
                ? tessellateRoundDisc(center: p0, radius: safeHW0, color: color, segments: max(capSegments * 2, 10))
                : []
        }

        let dir = (p1 - p0) / dist
        let normal = SIMD2<Float>(-dir.y, dir.x)
        let ribbonFlag = CanvasVertex.Flags.strokeRibbon.rawValue

        var out: [CanvasVertex] = []
        out.reserveCapacity(6 + capSegments * 6)

        if includeStartCap {
            appendSemiCircleCap(
                into: &out,
                center: p0,
                outwardDir: -dir,
                radius: safeHW0,
                color: color,
                segments: capSegments
            )
        }

        let v0L = CanvasVertex(position: p0 + normal * safeHW0, color: color, uv: normal, edgeDistance: 1.0, halfWidth: safeHW0, flags: ribbonFlag)
        let v0R = CanvasVertex(position: p0 - normal * safeHW0, color: color, uv: -normal, edgeDistance: -1.0, halfWidth: safeHW0, flags: ribbonFlag)
        let v1L = CanvasVertex(position: p1 + normal * safeHW1, color: color, uv: normal, edgeDistance: 1.0, halfWidth: safeHW1, flags: ribbonFlag)
        let v1R = CanvasVertex(position: p1 - normal * safeHW1, color: color, uv: -normal, edgeDistance: -1.0, halfWidth: safeHW1, flags: ribbonFlag)

        out.append(v0L)
        out.append(v0R)
        out.append(v1R)
        out.append(v0L)
        out.append(v1R)
        out.append(v1L)

        appendSemiCircleCap(
            into: &out,
            center: p1,
            outwardDir: dir,
            radius: safeHW1,
            color: color,
            segments: capSegments
        )
        return out
    }

    // MARK: - Arrowheads

    /// Tessellates an Excalidraw arrowhead (`"arrow"`, `"triangle"`, `"bar"`, `"dot"`) at `tip`
    /// arriving from `from`.
    public static func tessellateArrowhead(
        tip: SIMD2<Float>,
        from: SIMD2<Float>,
        style: String,
        strokeWidth: Float,
        color: SIMD4<Float>
    ) -> TessellatedMesh {
        guard tip.x.isFinite, tip.y.isFinite, from.x.isFinite, from.y.isFinite else {
            return TessellatedMesh()
        }
        let dir = safeNormalize(tip - from, fallback: SIMD2<Float>(1, 0))
        let perp = SIMD2<Float>(-dir.y, dir.x)
        let size = max(12.0, strokeWidth * 5.0)

        switch style.lowercased() {
        case "triangle":
            let baseCenter = tip - dir * size
            let wing = size * 0.42
            let p1 = baseCenter + perp * wing
            let p2 = baseCenter - perp * wing
            let fills = makeTriangle(tip, p1, p2, color: color)
            let outline = tessellatePolyline([tip, p1, p2], width: strokeWidth, color: color, closed: true)
            return TessellatedMesh(fillVertices: fills, strokeVertices: outline)

        case "bar":
            let wing = size * 0.5
            let p1 = tip + perp * wing
            let p2 = tip - perp * wing
            let stroke = tessellatePolyline([p1, p2], width: strokeWidth, color: color, closed: false)
            return TessellatedMesh(strokeVertices: stroke)

        case "dot":
            let r = max(strokeWidth * 2.2, 4.0)
            let disc = tessellateRoundDisc(center: tip, radius: r, color: color, segments: 16)
            return TessellatedMesh(strokeVertices: disc)

        case "arrow", "crowfoot_one", "crowfoot_many", "crowfoot_one_or_many":
            // Classic Excalidraw open V chevron arrowhead (two clean stroke wings).
            let wingLen = size
            let spread: Float = 0.48 // ~27.5 deg
            let cosA = cos(spread)
            let sinA = sin(spread)
            let back = -dir
            let leftWing = tip + SIMD2<Float>(back.x * cosA - back.y * sinA, back.x * sinA + back.y * cosA) * wingLen
            let rightWing = tip + SIMD2<Float>(back.x * cosA + back.y * sinA, -back.x * sinA + back.y * cosA) * wingLen
            let stroke = tessellatePolyline([leftWing, tip, rightWing], width: strokeWidth, color: color, closed: false)
            return TessellatedMesh(strokeVertices: stroke)

        default:
            return TessellatedMesh()
        }
    }

    // MARK: - Selection Box, 8 Resize Handles, Rotation Knob, & Marquee

    /// Returns the exact scene-space center positions of the 8 resize handles + rotation knob for a bounds rect.
    public static func selectionHandlePositions(
        for bounds: CGRect,
        zoom: Float,
        paddingPoints: Float = 6.0,
        rotationOffsetPoints: Float = 22.0
    ) -> [(kind: SelectionHandleKind, position: SIMD2<Float>)] {
        let safeZoom = max(zoom, 0.05)
        let pad = CGFloat(paddingPoints / safeZoom)
        let r = bounds.insetBy(dx: -pad, dy: -pad)
        let rotOffset = CGFloat(rotationOffsetPoints / safeZoom)

        return [
            (.topLeft, SIMD2<Float>(Float(r.minX), Float(r.minY))),
            (.top, SIMD2<Float>(Float(r.midX), Float(r.minY))),
            (.topRight, SIMD2<Float>(Float(r.maxX), Float(r.minY))),
            (.right, SIMD2<Float>(Float(r.maxX), Float(r.midY))),
            (.bottomRight, SIMD2<Float>(Float(r.maxX), Float(r.maxY))),
            (.bottom, SIMD2<Float>(Float(r.midX), Float(r.maxY))),
            (.bottomLeft, SIMD2<Float>(Float(r.minX), Float(r.maxY))),
            (.left, SIMD2<Float>(Float(r.minX), Float(r.midY))),
            (.rotation, SIMD2<Float>(Float(r.midX), Float(r.minY - rotOffset))),
        ]
    }

    /// Tessellates an Excalidraw-style selection bounding box, 8 crisp resize handles, and top rotation handle.
    ///
    /// Handle and stroke widths are scaled inversely by `zoom` so selection chrome stays a consistent
    /// comfortable size on screen at any zoom level.
    public static func tessellateSelectionBox(
        bounds: CGRect,
        zoom: Float,
        accentColor: SIMD4<Float> = SIMD4<Float>(0.412, 0.396, 0.859, 1.0), // Excalidraw indigo #6965db
        handleFillColor: SIMD4<Float> = SIMD4<Float>(1.0, 1.0, 1.0, 1.0)
    ) -> TessellatedMesh {
        guard bounds.width.isFinite, bounds.height.isFinite,
              bounds.minX.isFinite, bounds.minY.isFinite else {
            return TessellatedMesh()
        }

        let safeZoom = max(zoom, 0.05)
        let pad = CGFloat(6.0 / safeZoom)
        let padded = bounds.insetBy(dx: -pad, dy: -pad)
        let strokeW = 1.5 / safeZoom
        let handleSize = CGFloat(8.0 / safeZoom)
        let halfHandle = handleSize * 0.5

        var fills: [CanvasVertex] = []
        var strokes: [CanvasVertex] = []

        // Selection frame outline.
        let corners: [SIMD2<Float>] = [
            SIMD2<Float>(Float(padded.minX), Float(padded.minY)),
            SIMD2<Float>(Float(padded.maxX), Float(padded.minY)),
            SIMD2<Float>(Float(padded.maxX), Float(padded.maxY)),
            SIMD2<Float>(Float(padded.minX), Float(padded.maxY)),
        ]
        strokes.append(contentsOf: tessellatePolyline(corners, width: strokeW, color: accentColor, closed: true))

        let handles = selectionHandlePositions(for: bounds, zoom: safeZoom)
        let topMid = SIMD2<Float>(Float(padded.midX), Float(padded.minY))

        for (kind, pos) in handles {
            if kind == .rotation {
                // Stem line connecting top-center to circular rotation knob.
                strokes.append(contentsOf: tessellatePolyline([topMid, pos], width: strokeW, color: accentColor, closed: false))
                let knobRadius = Float(halfHandle * 1.15)
                strokes.append(contentsOf: tessellateRoundDisc(center: pos, radius: knobRadius, color: accentColor, segments: 16))
                let innerRadius = max(knobRadius - strokeW, knobRadius * 0.55)
                strokes.append(contentsOf: tessellateRoundDisc(center: pos, radius: innerRadius, color: handleFillColor, segments: 16))
            } else {
                let hRect = CGRect(
                    x: CGFloat(pos.x) - halfHandle,
                    y: CGFloat(pos.y) - halfHandle,
                    width: handleSize,
                    height: handleSize
                )
                fills.append(contentsOf: tessellateFilledRect(hRect, color: handleFillColor))
                let hCorners: [SIMD2<Float>] = [
                    SIMD2<Float>(Float(hRect.minX), Float(hRect.minY)),
                    SIMD2<Float>(Float(hRect.maxX), Float(hRect.minY)),
                    SIMD2<Float>(Float(hRect.maxX), Float(hRect.maxY)),
                    SIMD2<Float>(Float(hRect.minX), Float(hRect.maxY)),
                ]
                strokes.append(contentsOf: tessellatePolyline(hCorners, width: strokeW, color: accentColor, closed: true))
            }
        }

        return TessellatedMesh(fillVertices: fills, strokeVertices: strokes)
    }

    /// Tessellates a translucent drag-selection marquee box.
    public static func tessellateMarquee(
        rect: CGRect,
        zoom: Float,
        accentColor: SIMD4<Float> = SIMD4<Float>(0.412, 0.396, 0.859, 1.0)
    ) -> TessellatedMesh {
        let normalized = rect.standardized
        guard normalized.width > 0.01, normalized.height > 0.01 else {
            return TessellatedMesh()
        }
        let safeZoom = max(zoom, 0.05)
        let fillTint = SIMD4<Float>(accentColor.x, accentColor.y, accentColor.z, 0.12)
        let fills = tessellateFilledRect(normalized, color: fillTint)
        let corners: [SIMD2<Float>] = [
            SIMD2<Float>(Float(normalized.minX), Float(normalized.minY)),
            SIMD2<Float>(Float(normalized.maxX), Float(normalized.minY)),
            SIMD2<Float>(Float(normalized.maxX), Float(normalized.maxY)),
            SIMD2<Float>(Float(normalized.minX), Float(normalized.maxY)),
        ]
        let strokes = tessellatePolyline(corners, width: 1.25 / safeZoom, color: accentColor, closed: true)
        return TessellatedMesh(fillVertices: fills, strokeVertices: strokes)
    }

    // MARK: - Internal Geometry Primitives

    internal static func tessellateRoundDisc(
        center: SIMD2<Float>,
        radius: Float,
        color: SIMD4<Float>,
        segments: Int
    ) -> [CanvasVertex] {
        let segs = max(segments, 8)
        let r = max(radius, 0.25)
        var out: [CanvasVertex] = []
        out.reserveCapacity(segs * 3)
        let flag = CanvasVertex.Flags.roundCap.rawValue

        let centerVertex = CanvasVertex(
            position: center,
            color: color,
            uv: .zero,
            edgeDistance: 0.0,
            halfWidth: r,
            flags: flag
        )

        let step = (2.0 * Float.pi) / Float(segs)
        for i in 0..<segs {
            let a0 = Float(i) * step
            let a1 = Float(i + 1) * step
            let u0 = SIMD2<Float>(cos(a0), sin(a0))
            let u1 = SIMD2<Float>(cos(a1), sin(a1))
            let v0 = CanvasVertex(
                position: center + u0 * r,
                color: color,
                uv: u0,
                edgeDistance: 1.0,
                halfWidth: r,
                flags: flag
            )
            let v1 = CanvasVertex(
                position: center + u1 * r,
                color: color,
                uv: u1,
                edgeDistance: 1.0,
                halfWidth: r,
                flags: flag
            )
            out.append(centerVertex)
            out.append(v0)
            out.append(v1)
        }
        return out
    }

    private static func appendSemiCircleCap(
        into vertices: inout [CanvasVertex],
        center: SIMD2<Float>,
        outwardDir: SIMD2<Float>,
        radius: Float,
        color: SIMD4<Float>,
        segments: Int
    ) {
        let segs = max(segments, 6)
        let dir = safeNormalize(outwardDir, fallback: SIMD2<Float>(1, 0))
        let baseAngle = atan2(dir.y, dir.x)
        let startAngle = baseAngle - Float.pi * 0.5
        let step = Float.pi / Float(segs)
        let flag = CanvasVertex.Flags.roundCap.rawValue

        let centerVertex = CanvasVertex(
            position: center,
            color: color,
            uv: .zero,
            edgeDistance: 0.0,
            halfWidth: radius,
            flags: flag
        )

        for i in 0..<segs {
            let a0 = startAngle + Float(i) * step
            let a1 = startAngle + Float(i + 1) * step
            let u0 = SIMD2<Float>(cos(a0), sin(a0))
            let u1 = SIMD2<Float>(cos(a1), sin(a1))
            let v0 = CanvasVertex(
                position: center + u0 * radius,
                color: color,
                uv: u0,
                edgeDistance: 1.0,
                halfWidth: radius,
                flags: flag
            )
            let v1 = CanvasVertex(
                position: center + u1 * radius,
                color: color,
                uv: u1,
                edgeDistance: 1.0,
                halfWidth: radius,
                flags: flag
            )
            vertices.append(centerVertex)
            vertices.append(v0)
            vertices.append(v1)
        }
    }

    private static func appendArcWedge(
        into vertices: inout [CanvasVertex],
        center: SIMD2<Float>,
        fromNormal: SIMD2<Float>,
        toNormal: SIMD2<Float>,
        radius: Float,
        color: SIMD4<Float>,
        segments: Int
    ) {
        let a0 = atan2(fromNormal.y, fromNormal.x)
        let a1 = atan2(toNormal.y, toNormal.x)
        var delta = a1 - a0
        while delta > Float.pi { delta -= 2.0 * Float.pi }
        while delta < -Float.pi { delta += 2.0 * Float.pi }
        if abs(delta) < 1e-3 { return }

        let segs = max(segments, 3)
        let step = delta / Float(segs)
        let flag = CanvasVertex.Flags.roundCap.rawValue

        let centerVertex = CanvasVertex(
            position: center,
            color: color,
            uv: .zero,
            edgeDistance: 0.0,
            halfWidth: radius,
            flags: flag
        )

        for i in 0..<segs {
            let ang0 = a0 + Float(i) * step
            let ang1 = a0 + Float(i + 1) * step
            let u0 = SIMD2<Float>(cos(ang0), sin(ang0))
            let u1 = SIMD2<Float>(cos(ang1), sin(ang1))
            let v0 = CanvasVertex(
                position: center + u0 * radius,
                color: color,
                uv: u0,
                edgeDistance: 1.0,
                halfWidth: radius,
                flags: flag
            )
            let v1 = CanvasVertex(
                position: center + u1 * radius,
                color: color,
                uv: u1,
                edgeDistance: 1.0,
                halfWidth: radius,
                flags: flag
            )
            vertices.append(centerVertex)
            vertices.append(v0)
            vertices.append(v1)
        }
    }

    private static func makeTriangle(
        _ a: SIMD2<Float>,
        _ b: SIMD2<Float>,
        _ c: SIMD2<Float>,
        color: SIMD4<Float>
    ) -> [CanvasVertex] {
        let f = CanvasVertex.Flags.fill.rawValue
        return [
            CanvasVertex(position: a, color: color, flags: f),
            CanvasVertex(position: b, color: color, flags: f),
            CanvasVertex(position: c, color: color, flags: f),
        ]
    }

    internal static func rotatePoint(_ p: SIMD2<Float>, around center: SIMD2<Float>, angle: Float) -> SIMD2<Float> {
        if abs(angle) < 1e-6 { return p }
        let d = p - center
        let c = cos(angle)
        let s = sin(angle)
        return SIMD2<Float>(center.x + d.x * c - d.y * s, center.y + d.x * s + d.y * c)
    }

    internal static func sanitizePolyline(_ raw: [SIMD2<Float>]) -> [SIMD2<Float>] {
        var out: [SIMD2<Float>] = []
        out.reserveCapacity(raw.count)
        for p in raw {
            guard p.x.isFinite && p.y.isFinite else { continue }
            if let last = out.last, simd_distance(last, p) < 1e-4 {
                continue
            }
            out.append(p)
        }
        return out
    }

    private static func sanitizeClosedPolygon(_ raw: [SIMD2<Float>]) -> [SIMD2<Float>] {
        var pts = sanitizePolyline(raw)
        if pts.count >= 2, let first = pts.first, let last = pts.last, simd_distance(first, last) < 1e-4 {
            pts.removeLast()
        }
        return pts
    }

    private static func polygonSignedArea(_ pts: [SIMD2<Float>]) -> Float {
        var area2: Float = 0
        let n = pts.count
        for i in 0..<n {
            let p0 = pts[i]
            let p1 = pts[(i + 1) % n]
            area2 += (p0.x * p1.y - p1.x * p0.y)
        }
        return area2 * 0.5
    }

    private static func isConvexCCW(_ pts: [SIMD2<Float>]) -> Bool {
        let n = pts.count
        guard n >= 3 else { return false }
        for i in 0..<n {
            let a = pts[i]
            let b = pts[(i + 1) % n]
            let c = pts[(i + 2) % n]
            if cross2D(b - a, c - b) < -1e-5 {
                return false
            }
        }
        return true
    }

    private static func cross2D(_ a: SIMD2<Float>, _ b: SIMD2<Float>) -> Float {
        a.x * b.y - a.y * b.x
    }

    private static func pointInTriangle(
        _ p: SIMD2<Float>,
        _ a: SIMD2<Float>,
        _ b: SIMD2<Float>,
        _ c: SIMD2<Float>
    ) -> Bool {
        let c1 = cross2D(b - a, p - a)
        let c2 = cross2D(c - b, p - b)
        let c3 = cross2D(a - c, p - c)
        return c1 >= -1e-6 && c2 >= -1e-6 && c3 >= -1e-6
    }

    private static func safeNormalize(_ v: SIMD2<Float>, fallback: SIMD2<Float>) -> SIMD2<Float> {
        let len = simd_length(v)
        guard len > 1e-6 && len.isFinite else { return fallback }
        return v / len
    }
}
