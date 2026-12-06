import Foundation
import CoreGraphics
import simd

// MARK: - Deterministic Seeded PRNG (RoughJS Park-Miller LCG)

/// Deterministic seeded PRNG matching RoughJS's `48271` multiplicative LCG so the same
/// `element.seed` always produces identical hand-drawn geometry across renders and devices.
public struct SeededRNG: Sendable {
    private var state: UInt64

    public init(seed: Int) {
        let masked = UInt64(bitPattern: Int64(seed)) & 0x7FFF_FFFF
        self.state = masked == 0 ? 1 : masked
    }

    /// Returns a deterministic value in `[0, 1)`.
    public mutating func next() -> Double {
        state = (state &* 48271) & 0x7FFF_FFFF
        if state == 0 {
            state = 1
        }
        return Double(state) / Double(0x8000_0000 as UInt64)
    }

    /// Returns a deterministic value in `[-1, 1)`.
    public mutating func nextSigned() -> Double {
        next() * 2.0 - 1.0
    }

    /// Returns a deterministic value in `[min, max)`.
    public mutating func range(_ min: Double, _ max: Double) -> Double {
        min + next() * (max - min)
    }
}

// MARK: - Sketch Primitives

public struct SketchPoint: Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public init(_ point: CGPoint) {
        self.x = Double(point.x)
        self.y = Double(point.y)
    }

    public var cgPoint: CGPoint {
        CGPoint(x: x, y: y)
    }
}

public struct PressureSample: Equatable, Hashable, Sendable {
    public var point: SketchPoint
    public var width: Double

    public init(point: SketchPoint, width: Double) {
        self.point = point
        self.width = width
    }
}

/// Geometry primitives emitted by `RoughGenerator` in scene coordinates, ready for Metal
/// tessellation or CoreGraphics rasterization.
public enum SketchPrimitive: Equatable, Sendable {
    /// Filled polygon in scene coordinates.
    case fillPolygon(points: [SketchPoint], color: String, opacity: Double)

    /// Uniform-width polyline stroke in scene coordinates.
    case strokePolyline(
        points: [SketchPoint],
        closed: Bool,
        color: String,
        strokeWidth: Double,
        strokeStyle: String,
        opacity: Double
    )

    /// Variable-width pressure-sensitive stroke ribbon (used for `freedraw` strokes).
    case variableWidthStroke(
        samples: [PressureSample],
        color: String,
        opacity: Double
    )
}

// MARK: - Resize Handle

public enum ResizeHandle: String, CaseIterable, Equatable, Hashable, Sendable {
    case topLeft
    case top
    case topRight
    case right
    case bottomRight
    case bottom
    case bottomLeft
    case left
}

/// Curve/corner rendering style for linear elements (`.line` and `.arrow`).
public enum LinearEdgeStyle: String, CaseIterable, Equatable, Sendable {
    /// 2-point straight segment with no curve (`roundness = nil`).
    case straight
    /// Multi-point polyline with crisp angular corners (`roundness = nil`).
    case sharp
    /// Smooth Catmull-Rom curve passing through 3+ control points (`roundness = .proportional`).
    case curved
}

// MARK: - Element Geometry & Hit Testing

public enum ElementGeometry {
    /// Returns true when `element` is a multi-point `.line` or `.arrow` rendered as a smooth curve.
    public static func isCurvedLinear(_ element: ExcalidrawElement) -> Bool {
        (element.type == .line || element.type == .arrow)
            && element.roundness != nil
            && element.elbowed != true
            && (element.packedPoints?.count ?? 0) >= 3
    }

    /// Evaluates a Catmull-Rom spline through `points` (identical to `RoughGenerator`'s curved line math).
    public static func catmullRomSpline(_ points: [CGPoint], subdivisions: Int = 8) -> [CGPoint] {
        guard points.count >= 3 else { return points }
        let steps = max(subdivisions, 2)
        var result: [CGPoint] = []
        result.reserveCapacity((points.count - 1) * steps + 1)
        let n = points.count
        for i in 0..<(n - 1) {
            let p0 = points[max(i - 1, 0)]
            let p1 = points[i]
            let p2 = points[i + 1]
            let p3 = points[min(i + 2, n - 1)]
            for s in 0..<steps {
                let t = Double(s) / Double(steps)
                let t2 = t * t
                let t3 = t2 * t
                let x = 0.5 * (
                    (2.0 * Double(p1.x)) +
                    (-Double(p0.x) + Double(p2.x)) * t +
                    (2.0 * Double(p0.x) - 5.0 * Double(p1.x) + 4.0 * Double(p2.x) - Double(p3.x)) * t2 +
                    (-Double(p0.x) + 3.0 * Double(p1.x) - 3.0 * Double(p2.x) + Double(p3.x)) * t3
                )
                let y = 0.5 * (
                    (2.0 * Double(p1.y)) +
                    (-Double(p0.y) + Double(p2.y)) * t +
                    (2.0 * Double(p0.y) - 5.0 * Double(p1.y) + 4.0 * Double(p2.y) - Double(p3.y)) * t2 +
                    (-Double(p0.y) + 3.0 * Double(p1.y) - 3.0 * Double(p2.y) + Double(p3.y)) * t3
                )
                result.append(CGPoint(x: x, y: y))
            }
        }
        if let last = points.last {
            result.append(last)
        }
        return result
    }

    /// Returns unrotated scene-space control points for a `.line` or `.arrow` element.
    public static func unrotatedLinearPoints(of element: ExcalidrawElement) -> [CGPoint] {
        if let packed = element.packedPoints, !packed.isEmpty {
            return packed.map { CGPoint(x: element.x + $0.x, y: element.y + $0.y) }
        }
        return [
            CGPoint(x: element.x, y: element.y),
            CGPoint(x: element.x + element.width, y: element.y + element.height)
        ]
    }

    /// Returns final scene-space control points (accounting for `element.angle`) for a `.line` or `.arrow`.
    public static func linearScenePoints(of element: ExcalidrawElement) -> [CGPoint] {
        let basePts = unrotatedLinearPoints(of: element)
        guard abs(element.angle) > 1e-6 else { return basePts }
        let box = boundingBox(of: element)
        let center = CGPoint(x: box.midX, y: box.midY)
        return basePts.map { rotate($0, around: center, by: element.angle) }
    }

    /// Returns the rendered scene-space path points for a `.line` or `.arrow` (curved spline or straight segments).
    public static func linearPathPoints(of element: ExcalidrawElement, subdivisions: Int = 8) -> [CGPoint] {
        let basePts = unrotatedLinearPoints(of: element)
        let sampled = isCurvedLinear(element)
            ? catmullRomSpline(basePts, subdivisions: subdivisions)
            : basePts
        guard abs(element.angle) > 1e-6 else { return sampled }
        let box = boundingBox(of: element)
        let center = CGPoint(x: box.midX, y: box.midY)
        return sampled.map { rotate($0, around: center, by: element.angle) }
    }

    /// Returns the `count - 1` segment midpoint handle positions in scene space.
    /// For curved lines (`roundness != nil`), each midpoint sits exactly on the Catmull-Rom curve (`t = 0.5`).
    public static func linearSegmentMidpoints(of element: ExcalidrawElement) -> [CGPoint] {
        let pts = unrotatedLinearPoints(of: element)
        guard pts.count >= 2 else { return [] }
        let curved = isCurvedLinear(element)
        let n = pts.count
        var mids: [CGPoint] = []
        mids.reserveCapacity(n - 1)
        for i in 0..<(n - 1) {
            if curved {
                let p0 = pts[max(i - 1, 0)]
                let p1 = pts[i]
                let p2 = pts[i + 1]
                let p3 = pts[min(i + 2, n - 1)]
                let mx = (-Double(p0.x) + 9.0 * Double(p1.x) + 9.0 * Double(p2.x) - Double(p3.x)) / 16.0
                let my = (-Double(p0.y) + 9.0 * Double(p1.y) + 9.0 * Double(p2.y) - Double(p3.y)) / 16.0
                mids.append(CGPoint(x: mx, y: my))
            } else {
                mids.append(CGPoint(
                    x: (pts[i].x + pts[i + 1].x) * 0.5,
                    y: (pts[i].y + pts[i + 1].y) * 0.5
                ))
            }
        }
        guard abs(element.angle) > 1e-6 else { return mids }
        let box = boundingBox(of: element)
        let center = CGPoint(x: box.midX, y: box.midY)
        return mids.map { rotate($0, around: center, by: element.angle) }
    }

    /// Computes the arc-length midpoint along a linear element's rendered path (accurate for both straight and curved lines).
    public static func linearArcMidpoint(of element: ExcalidrawElement) -> CGPoint {
        let pts = linearPathPoints(of: element, subdivisions: 8)
        guard pts.count >= 2 else {
            let box = boundingBox(of: element)
            return CGPoint(x: box.midX, y: box.midY)
        }
        var totalLen: CGFloat = 0
        var segLens: [CGFloat] = []
        segLens.reserveCapacity(pts.count - 1)
        for i in 0..<(pts.count - 1) {
            let d = hypot(pts[i + 1].x - pts[i].x, pts[i + 1].y - pts[i].y)
            segLens.append(d)
            totalLen += d
        }
        guard totalLen > 1e-4 else { return pts[0] }
        let target = totalLen * 0.5
        var accum: CGFloat = 0
        for i in 0..<segLens.count {
            let len = segLens[i]
            if accum + len >= target && len > 1e-6 {
                let t = (target - accum) / len
                return CGPoint(
                    x: pts[i].x + (pts[i + 1].x - pts[i].x) * t,
                    y: pts[i].y + (pts[i + 1].y - pts[i].y) * t
                )
            }
            accum += len
        }
        return pts[pts.count / 2]
    }

    /// Normalizes absolute scene-space points into Excalidraw's canonical `(origin, packedPoints, width, height)`
    /// representation where `packedPoints[0] == (0, 0)`.
    public static func normalizedLinearPoints(
        _ absolutePoints: [CGPoint]
    ) -> (origin: CGPoint, packed: ContiguousArray<SIMD2<Double>>, width: Double, height: Double) {
        guard let first = absolutePoints.first else {
            return (.zero, ContiguousArray([SIMD2<Double>(0, 0), SIMD2<Double>(1, 0)]), 1.0, 0.0)
        }
        var packed = ContiguousArray<SIMD2<Double>>()
        packed.reserveCapacity(absolutePoints.count)
        var minX = 0.0, maxX = 0.0
        var minY = 0.0, maxY = 0.0
        for pt in absolutePoints {
            let rx = Double(pt.x - first.x)
            let ry = Double(pt.y - first.y)
            packed.append(SIMD2<Double>(rx, ry))
            minX = min(minX, rx); maxX = max(maxX, rx)
            minY = min(minY, ry); maxY = max(maxY, ry)
        }
        return (first, packed, maxX - minX, maxY - minY)
    }

    /// Returns the unrotated axis-aligned bounding box of `element` in scene coordinates,
    /// matching `rust-server/src/diagram.rs`'s `element_bbox` and enclosing curved spline overshoots.
    public static func boundingBox(of element: ExcalidrawElement) -> CGRect {
        if let points = element.packedPoints, !points.isEmpty {
            if isCurvedLinear(element) {
                let raw = points.map { CGPoint(x: element.x + $0.x, y: element.y + $0.y) }
                let sampled = catmullRomSpline(raw, subdivisions: 8)
                var minX = Double.infinity
                var minY = Double.infinity
                var maxX = -Double.infinity
                var maxY = -Double.infinity
                for pt in sampled {
                    minX = min(minX, Double(pt.x))
                    minY = min(minY, Double(pt.y))
                    maxX = max(maxX, Double(pt.x))
                    maxY = max(maxY, Double(pt.y))
                }
                if minX.isFinite {
                    return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
                }
            }
            var minX = Double.infinity
            var minY = Double.infinity
            var maxX = -Double.infinity
            var maxY = -Double.infinity
            for pt in points {
                let px = element.x + pt.x
                let py = element.y + pt.y
                minX = min(minX, px)
                minY = min(minY, py)
                maxX = max(maxX, px)
                maxY = max(maxY, py)
            }
            if minX.isFinite {
                return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            }
        }
        let minX = min(element.x, element.x + element.width)
        let minY = min(element.y, element.y + element.height)
        return CGRect(
            x: minX,
            y: minY,
            width: abs(element.width),
            height: abs(element.height)
        )
    }

    /// Returns the scene-space axis-aligned bounding box accounting for `element.angle`.
    public static func rotatedBoundingBox(of element: ExcalidrawElement) -> CGRect {
        let base = boundingBox(of: element)
        guard abs(element.angle) > 1e-6 else { return base }
        let center = CGPoint(x: base.midX, y: base.midY)
        let corners = [
            CGPoint(x: base.minX, y: base.minY),
            CGPoint(x: base.maxX, y: base.minY),
            CGPoint(x: base.maxX, y: base.maxY),
            CGPoint(x: base.minX, y: base.maxY)
        ].map { rotate($0, around: center, by: element.angle) }

        var minX = Double.infinity
        var minY = Double.infinity
        var maxX = -Double.infinity
        var maxY = -Double.infinity
        for c in corners {
            minX = min(minX, Double(c.x))
            minY = min(minY, Double(c.y))
            maxX = max(maxX, Double(c.x))
            maxY = max(maxY, Double(c.y))
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Union bounding box across all non-deleted elements in the array.
    public static func sceneBounds(of elements: [ExcalidrawElement]) -> CGRect? {
        var result: CGRect?
        for el in elements where !el.isDeleted {
            let box = rotatedBoundingBox(of: el)
            if let existing = result {
                result = existing.union(box)
            } else {
                result = box
            }
        }
        return result
    }

    /// Computes the arrow anchor point on `element`'s outer border facing `target` with visual `gap`,
    /// matching `rust-server/src/diagram.rs`'s `anchor_point`.
    public static func anchorPoint(
        for element: ExcalidrawElement,
        toward target: CGPoint,
        gap: Double = 6.0
    ) -> CGPoint {
        let rect = boundingBox(of: element)
        let cx = Double(rect.midX)
        let cy = Double(rect.midY)
        let dx = Double(target.x) - cx
        let dy = Double(target.y) - cy

        if abs(dx) < 1e-6 && abs(dy) < 1e-6 {
            return CGPoint(x: Double(rect.maxX), y: cy)
        }

        let rx = max(Double(rect.width) * 0.5, 1.0)
        let ry = max(Double(rect.height) * 0.5, 1.0)

        let ux: Double
        let uy: Double
        switch element.type {
        case .ellipse:
            let norm = max(hypot(dx / rx, dy / ry), 1e-6)
            ux = dx / norm
            uy = dy / norm
        case .diamond:
            let norm = max(abs(dx) / rx + abs(dy) / ry, 1e-6)
            ux = dx / norm
            uy = dy / norm
        default:
            let scale = max(max(abs(dx) / rx, abs(dy) / ry), 1e-6)
            ux = dx / scale
            uy = dy / scale
        }

        let len = max(hypot(ux, uy), 1e-6)
        return CGPoint(
            x: cx + ux + (ux / len) * gap,
            y: cy + uy + (uy / len) * gap
        )
    }

    /// Returns the 8 resize handle positions in scene coordinates for a selection rectangle.
    public static func resizeHandles(for bounds: CGRect) -> [ResizeHandle: CGPoint] {
        [
            .topLeft: CGPoint(x: bounds.minX, y: bounds.minY),
            .top: CGPoint(x: bounds.midX, y: bounds.minY),
            .topRight: CGPoint(x: bounds.maxX, y: bounds.minY),
            .right: CGPoint(x: bounds.maxX, y: bounds.midY),
            .bottomRight: CGPoint(x: bounds.maxX, y: bounds.maxY),
            .bottom: CGPoint(x: bounds.midX, y: bounds.maxY),
            .bottomLeft: CGPoint(x: bounds.minX, y: bounds.maxY),
            .left: CGPoint(x: bounds.minX, y: bounds.midY)
        ]
    }

    /// Rotates a point around `center` by `angle` radians.
    public static func rotate(_ point: CGPoint, around center: CGPoint, by angle: Double) -> CGPoint {
        guard abs(angle) > 1e-9 else { return point }
        let c = cos(angle)
        let s = sin(angle)
        let dx = Double(point.x - center.x)
        let dy = Double(point.y - center.y)
        return CGPoint(
            x: Double(center.x) + dx * c - dy * s,
            y: Double(center.y) + dx * s + dy * c
        )
    }

    /// Shortest Euclidean distance from `point` to line segment `start -> end`.
    public static func distanceToSegment(point: CGPoint, start: CGPoint, end: CGPoint) -> Double {
        let px = Double(point.x)
        let py = Double(point.y)
        let ax = Double(start.x)
        let ay = Double(start.y)
        let bx = Double(end.x)
        let by = Double(end.y)

        let abx = bx - ax
        let aby = by - ay
        let lenSq = abx * abx + aby * aby
        if lenSq < 1e-9 {
            return hypot(px - ax, py - ay)
        }
        let t = min(max(((px - ax) * abx + (py - ay) * aby) / lenSq, 0.0), 1.0)
        let projX = ax + t * abx
        let projY = ay + t * aby
        return hypot(px - projX, py - projY)
    }

    /// Shape-accurate hit testing in scene coordinates.
    public static func hitTest(
        point: CGPoint,
        element: ExcalidrawElement,
        tolerance: Double = 8.0
    ) -> Bool {
        guard !element.isDeleted else { return false }

        let box = boundingBox(of: element)
        let center = CGPoint(x: box.midX, y: box.midY)
        let localPoint = abs(element.angle) > 1e-6
            ? rotate(point, around: center, by: -element.angle)
            : point

        let threshold = max(tolerance, element.strokeWidth * 0.5 + 4.0)
        let isFilled = !isTransparent(element.backgroundColor)

        switch element.type {
        case .text, .image:
            return box.insetBy(dx: -tolerance, dy: -tolerance).contains(localPoint)

        case .rectangle, .frame:
            let expanded = box.insetBy(dx: -threshold, dy: -threshold)
            guard expanded.contains(localPoint) else { return false }
            if isFilled && element.type == .rectangle {
                return true
            }
            let inner = box.insetBy(dx: threshold, dy: threshold)
            if inner.width > 0 && inner.height > 0 && inner.contains(localPoint) {
                return false
            }
            return true

        case .ellipse:
            let rx = max(Double(box.width) * 0.5, 1.0)
            let ry = max(Double(box.height) * 0.5, 1.0)
            let dx = Double(localPoint.x - box.midX)
            let dy = Double(localPoint.y - box.midY)
            let outerNorm = hypot(dx / (rx + threshold), dy / (ry + threshold))
            guard outerNorm <= 1.0 else { return false }
            if isFilled {
                return true
            }
            let innerRx = rx - threshold
            let innerRy = ry - threshold
            if innerRx > 0 && innerRy > 0 {
                let innerNorm = hypot(dx / innerRx, dy / innerRy)
                return innerNorm >= 1.0
            }
            return true

        case .diamond:
            let expanded = box.insetBy(dx: -threshold, dy: -threshold)
            guard expanded.contains(localPoint) else { return false }

            let top = CGPoint(x: box.midX, y: box.minY)
            let right = CGPoint(x: box.maxX, y: box.midY)
            let bottom = CGPoint(x: box.midX, y: box.maxY)
            let left = CGPoint(x: box.minX, y: box.midY)

            if isFilled {
                let rx = max(Double(box.width) * 0.5, 1.0)
                let ry = max(Double(box.height) * 0.5, 1.0)
                let norm = abs(Double(localPoint.x - box.midX)) / rx + abs(Double(localPoint.y - box.midY)) / ry
                if norm <= 1.0 {
                    return true
                }
            }
            let edges = [(top, right), (right, bottom), (bottom, left), (left, top)]
            for (a, b) in edges {
                if distanceToSegment(point: localPoint, start: a, end: b) <= threshold {
                    return true
                }
            }
            return false

        case .arrow, .line, .freedraw:
            // Fast AABB reject avoids O(P) segment loops & heap allocations on distant strokes.
            let expanded = box.insetBy(dx: -threshold, dy: -threshold)
            guard expanded.contains(localPoint) else { return false }

            if let packed = element.packedPoints, !packed.isEmpty {
                if packed.count == 1 {
                    let p0 = CGPoint(x: element.x + packed[0].x, y: element.y + packed[0].y)
                    return hypot(Double(localPoint.x - p0.x), Double(localPoint.y - p0.y)) <= threshold
                }
                if isCurvedLinear(element) {
                    let raw = packed.map { CGPoint(x: element.x + $0.x, y: element.y + $0.y) }
                    let curvePts = catmullRomSpline(raw, subdivisions: 8)
                    for i in 0..<(curvePts.count - 1) {
                        if distanceToSegment(point: localPoint, start: curvePts[i], end: curvePts[i + 1]) <= threshold {
                            return true
                        }
                    }
                    if element.type == .line && isFilled && curvePts.count >= 3 {
                        if pointInPolygon(localPoint, polygon: curvePts) {
                            return true
                        }
                    }
                    return false
                }
                for i in 0..<(packed.count - 1) {
                    let a = CGPoint(x: element.x + packed[i].x, y: element.y + packed[i].y)
                    let b = CGPoint(x: element.x + packed[i + 1].x, y: element.y + packed[i + 1].y)
                    if distanceToSegment(point: localPoint, start: a, end: b) <= threshold {
                        return true
                    }
                }
                if element.type == .line && isFilled && packed.count >= 3 {
                    let poly = packed.map { CGPoint(x: element.x + $0.x, y: element.y + $0.y) }
                    if pointInPolygon(localPoint, polygon: poly) {
                        return true
                    }
                }
                return false
            }

            let a = CGPoint(x: element.x, y: element.y)
            let b = CGPoint(x: element.x + element.width, y: element.y + element.height)
            return distanceToSegment(point: localPoint, start: a, end: b) <= threshold
        }
    }

    /// Returns the topmost non-deleted element hit by `point`.
    public static func hitTestTopElement(
        at point: CGPoint,
        in elements: [ExcalidrawElement],
        tolerance: Double = 8.0
    ) -> ExcalidrawElement? {
        for element in elements.reversed() {
            if hitTest(point: point, element: element, tolerance: tolerance) {
                return element
            }
        }
        return nil
    }

    static func isTransparent(_ color: String) -> Bool {
        let lower = color.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.isEmpty || lower == "transparent" || lower == "none"
    }

    private static func pointInPolygon(_ point: CGPoint, polygon: [CGPoint]) -> Bool {
        guard polygon.count >= 3 else { return false }
        var inside = false
        var j = polygon.count - 1
        for i in 0..<polygon.count {
            let xi = Double(polygon[i].x), yi = Double(polygon[i].y)
            let xj = Double(polygon[j].x), yj = Double(polygon[j].y)
            let intersect = ((yi > Double(point.y)) != (yj > Double(point.y))) &&
                (Double(point.x) < (xj - xi) * (Double(point.y) - yi) / ((yj - yi) + 1e-12) + xi)
            if intersect { inside.toggle() }
            j = i
        }
        return inside
    }
}

// MARK: - SpatialElementIndex (Uniform Grid Hash for O(1) Hit Testing & Marquee Queries)

/// Uniform 2D spatial hash grid indexing active elements and their rotated AABBs in z-order.
public struct SpatialElementIndex: Sendable {
    private struct CellKey: Hashable, Sendable {
        let cx: Int
        let cy: Int
    }

    public let cellSize: CGFloat
    public let activeElements: [ExcalidrawElement]
    public let rotatedBounds: [CGRect]
    public let elementsByID: [String: ExcalidrawElement]
    private let cells: [CellKey: [Int]]

    public init(elements: [ExcalidrawElement], cellSize: CGFloat = 256.0) {
        let safeCell = max(cellSize, 32.0)
        self.cellSize = safeCell

        var active: [ExcalidrawElement] = []
        active.reserveCapacity(elements.count)
        for el in elements where !el.isDeleted {
            active.append(el)
        }
        self.activeElements = active

        var bounds: [CGRect] = []
        bounds.reserveCapacity(active.count)
        var byID: [String: ExcalidrawElement] = [:]
        byID.reserveCapacity(active.count)
        var grid: [CellKey: [Int]] = [:]

        let invCell = 1.0 / safeCell
        for (idx, el) in active.enumerated() {
            byID[el.id] = el
            let pad = CGFloat(max(el.strokeWidth * 0.5 + 6.0, 8.0))
            let box = ElementGeometry.rotatedBoundingBox(of: el)
            bounds.append(box)

            let padded = box.insetBy(dx: -pad, dy: -pad)
            guard padded.minX.isFinite, padded.minY.isFinite, padded.maxX.isFinite, padded.maxY.isFinite else {
                continue
            }
            let minCX = Int(floor(padded.minX * invCell))
            let maxCX = Int(floor(padded.maxX * invCell))
            let minCY = Int(floor(padded.minY * invCell))
            let maxCY = Int(floor(padded.maxY * invCell))

            // Cap cell span per giant background frame so pathological sizes stay O(1).
            if (maxCX - minCX + 1) * (maxCY - minCY + 1) <= 256 {
                for cy in minCY...maxCY {
                    for cx in minCX...maxCX {
                        grid[CellKey(cx: cx, cy: cy), default: []].append(idx)
                    }
                }
            } else {
                for idxKey in [CellKey(cx: Int.min, cy: Int.min)] {
                    grid[idxKey, default: []].append(idx)
                }
            }
        }

        self.rotatedBounds = bounds
        self.elementsByID = byID
        self.cells = grid
    }

    /// Hit-tests the topmost active element at `point` in `O(1)` average time using the spatial grid.
    public func hitTestTopElement(at point: CGPoint, tolerance: Double = 8.0) -> ExcalidrawElement? {
        guard !activeElements.isEmpty else { return nil }
        let tol = CGFloat(max(tolerance, 0))
        let invCell = 1.0 / cellSize
        let minCX = Int(floor((point.x - tol) * invCell))
        let maxCX = Int(floor((point.x + tol) * invCell))
        let minCY = Int(floor((point.y - tol) * invCell))
        let maxCY = Int(floor((point.y + tol) * invCell))

        var candidateIndices: [Int] = []
        if let oversized = cells[CellKey(cx: Int.min, cy: Int.min)] {
            candidateIndices.append(contentsOf: oversized)
        }
        for cy in minCY...maxCY {
            for cx in minCX...maxCX {
                if let bucket = cells[CellKey(cx: cx, cy: cy)] {
                    candidateIndices.append(contentsOf: bucket)
                }
            }
        }
        guard !candidateIndices.isEmpty else { return nil }

        // Sort descending by z-order index and deduplicate adjacent indices.
        if candidateIndices.count > 1 {
            candidateIndices.sort(by: >)
        }
        var lastTested = -1
        for idx in candidateIndices {
            if idx == lastTested { continue }
            lastTested = idx
            let box = rotatedBounds[idx].insetBy(dx: -tol - 6.0, dy: -tol - 6.0)
            guard box.contains(point) else { continue }
            if ElementGeometry.hitTest(point: point, element: activeElements[idx], tolerance: tolerance) {
                return activeElements[idx]
            }
        }
        return nil
    }

    /// Returns all top-level (`containerId == nil`) active element IDs whose rotated AABB intersects `rect`.
    public func topLevelElementIDs(intersecting rect: CGRect) -> Set<String> {
        let normalized = rect.standardized
        guard !activeElements.isEmpty, normalized.width >= 0, normalized.height >= 0 else { return [] }

        let invCell = 1.0 / cellSize
        let minCX = Int(floor(normalized.minX * invCell))
        let maxCX = Int(floor(normalized.maxX * invCell))
        let minCY = Int(floor(normalized.minY * invCell))
        let maxCY = Int(floor(normalized.maxY * invCell))
        let spanCount = (maxCX - minCX + 1) * (maxCY - minCY + 1)

        var matched: Set<String> = []
        if spanCount > 64 || spanCount > activeElements.count {
            for (idx, el) in activeElements.enumerated() where el.containerId == nil {
                if normalized.intersects(rotatedBounds[idx]) {
                    matched.insert(el.id)
                }
            }
            return matched
        }

        if let oversized = cells[CellKey(cx: Int.min, cy: Int.min)] {
            for idx in oversized {
                let el = activeElements[idx]
                if el.containerId == nil && normalized.intersects(rotatedBounds[idx]) {
                    matched.insert(el.id)
                }
            }
        }
        for cy in minCY...maxCY {
            for cx in minCX...maxCX {
                guard let bucket = cells[CellKey(cx: cx, cy: cy)] else { continue }
                for idx in bucket {
                    let el = activeElements[idx]
                    if el.containerId == nil && normalized.intersects(rotatedBounds[idx]) {
                        matched.insert(el.id)
                    }
                }
            }
        }
        return matched
    }
}

// MARK: - RoughGenerator

/// Deterministic hand-drawn geometry generator inspired by RoughJS.
/// Given an `ExcalidrawElement`, produces scene-space `SketchPrimitive`s that can be
/// tessellated into Metal vertices or rasterized with CoreGraphics.
public enum RoughGenerator {
    public static func generate(for element: ExcalidrawElement) -> [SketchPrimitive] {
        guard !element.isDeleted else { return [] }

        var rng = SeededRNG(seed: element.seed)
        let rawPrimitives: [SketchPrimitive]

        switch element.type {
        case .rectangle:
            rawPrimitives = generateRectangle(element, rng: &rng)
        case .ellipse:
            rawPrimitives = generateEllipse(element, rng: &rng)
        case .diamond:
            rawPrimitives = generateDiamond(element, rng: &rng)
        case .line:
            rawPrimitives = generateLinear(element, withArrowheads: false, rng: &rng)
        case .arrow:
            rawPrimitives = generateLinear(element, withArrowheads: true, rng: &rng)
        case .freedraw:
            rawPrimitives = generateFreedraw(element)
        case .frame:
            rawPrimitives = generateFrame(element)
        case .text, .image:
            rawPrimitives = []
        }

        guard abs(element.angle) > 1e-6, !rawPrimitives.isEmpty else {
            return rawPrimitives
        }
        let box = ElementGeometry.boundingBox(of: element)
        let center = CGPoint(x: box.midX, y: box.midY)
        return rawPrimitives.map { rotatePrimitive($0, around: center, by: element.angle) }
    }

    // MARK: Rectangle

    private static func generateRectangle(_ el: ExcalidrawElement, rng: inout SeededRNG) -> [SketchPrimitive] {
        let box = ElementGeometry.boundingBox(of: el)
        let x = Double(box.minX)
        let y = Double(box.minY)
        let w = Double(box.width)
        let h = Double(box.height)
        guard w > 0.1 || h > 0.1 else { return [] }

        let radius = cornerRadius(for: el, width: w, height: h)
        let fillPoly = radius > 0.5
            ? roundedRectPolygon(x: x, y: y, width: w, height: h, radius: radius)
            : [
                SketchPoint(x: x, y: y),
                SketchPoint(x: x + w, y: y),
                SketchPoint(x: x + w, y: y + h),
                SketchPoint(x: x, y: y + h)
            ]

        var result = generateFill(for: el, polygon: fillPoly, rng: &rng)
        let roughness = max(0, el.roughness)

        if radius > 0.5 {
            let passes = roughness > 0.05 ? 2 : 1
            for pass in 0..<passes {
                let jitterScale = roughness * (pass == 0 ? 1.0 : 0.75)
                let passPts = perturbClosedLoop(fillPoly, roughness: jitterScale, rng: &rng)
                result.append(.strokePolyline(
                    points: passPts,
                    closed: true,
                    color: el.strokeColor,
                    strokeWidth: el.strokeWidth,
                    strokeStyle: el.strokeStyle,
                    opacity: el.opacity
                ))
            }
        } else {
            let corners = [
                SketchPoint(x: x, y: y),
                SketchPoint(x: x + w, y: y),
                SketchPoint(x: x + w, y: y + h),
                SketchPoint(x: x, y: y + h)
            ]
            let passes = roughness > 0.05 ? 2 : 1
            for pass in 0..<passes {
                let scale = roughness * (pass == 0 ? 1.0 : 0.85)
                if scale <= 0.05 {
                    result.append(.strokePolyline(
                        points: corners,
                        closed: true,
                        color: el.strokeColor,
                        strokeWidth: el.strokeWidth,
                        strokeStyle: el.strokeStyle,
                        opacity: el.opacity
                    ))
                } else {
                    for i in 0..<4 {
                        let a = corners[i]
                        let b = corners[(i + 1) % 4]
                        let seg = sketchySegment(from: a, to: b, roughness: scale, rng: &rng)
                        result.append(.strokePolyline(
                            points: seg,
                            closed: false,
                            color: el.strokeColor,
                            strokeWidth: el.strokeWidth,
                            strokeStyle: el.strokeStyle,
                            opacity: el.opacity
                        ))
                    }
                }
            }
        }
        return result
    }

    private static func generateFrame(_ el: ExcalidrawElement) -> [SketchPrimitive] {
        let box = ElementGeometry.boundingBox(of: el)
        let corners = [
            SketchPoint(x: Double(box.minX), y: Double(box.minY)),
            SketchPoint(x: Double(box.maxX), y: Double(box.minY)),
            SketchPoint(x: Double(box.maxX), y: Double(box.maxY)),
            SketchPoint(x: Double(box.minX), y: Double(box.maxY))
        ]
        var result: [SketchPrimitive] = []
        if !ElementGeometry.isTransparent(el.backgroundColor) {
            result.append(.fillPolygon(points: corners, color: el.backgroundColor, opacity: el.opacity))
        }
        result.append(.strokePolyline(
            points: corners,
            closed: true,
            color: el.strokeColor,
            strokeWidth: el.strokeWidth,
            strokeStyle: el.strokeStyle,
            opacity: el.opacity
        ))
        return result
    }

    // MARK: Ellipse

    private static func generateEllipse(_ el: ExcalidrawElement, rng: inout SeededRNG) -> [SketchPrimitive] {
        let box = ElementGeometry.boundingBox(of: el)
        let cx = Double(box.midX)
        let cy = Double(box.midY)
        let rx = max(Double(box.width) * 0.5, 0.5)
        let ry = max(Double(box.height) * 0.5, 0.5)
        let steps = min(max(Int((rx + ry) * 0.45), 24), 64)

        var basePoly: [SketchPoint] = []
        basePoly.reserveCapacity(steps)
        for i in 0..<steps {
            let theta = (Double(i) / Double(steps)) * Double.pi * 2.0
            basePoly.append(SketchPoint(x: cx + cos(theta) * rx, y: cy + sin(theta) * ry))
        }

        var result = generateFill(for: el, polygon: basePoly, rng: &rng)
        let roughness = max(0, el.roughness)

        if roughness <= 0.05 {
            result.append(.strokePolyline(
                points: basePoly,
                closed: true,
                color: el.strokeColor,
                strokeWidth: el.strokeWidth,
                strokeStyle: el.strokeStyle,
                opacity: el.opacity
            ))
            return result
        }

        // Two hand-drawn slightly overlapping sketchy passes matching RoughJS ellipse character.
        for pass in 0..<2 {
            let maxOff = roughness * (pass == 0 ? 1.4 : 1.0)
            let startAngle = rng.range(0, Double.pi * 2.0)
            let overlap = Double.pi * 2.0 + rng.range(0.08, 0.22)
            let rxJitter = rx + rng.nextSigned() * maxOff * 0.8
            let ryJitter = ry + rng.nextSigned() * maxOff * 0.8
            let ox = rng.nextSigned() * maxOff * 0.6
            let oy = rng.nextSigned() * maxOff * 0.6

            var pts: [SketchPoint] = []
            let passSteps = steps + 3
            pts.reserveCapacity(passSteps + 1)
            for i in 0...passSteps {
                let t = Double(i) / Double(passSteps)
                let angle = startAngle + t * overlap
                let wobble = sin(angle * 3.0 + Double(pass)) * maxOff * 0.45
                let px = cx + ox + cos(angle) * (rxJitter + wobble) + rng.nextSigned() * maxOff * 0.25
                let py = cy + oy + sin(angle) * (ryJitter - wobble) + rng.nextSigned() * maxOff * 0.25
                pts.append(SketchPoint(x: px, y: py))
            }
            result.append(.strokePolyline(
                points: pts,
                closed: false,
                color: el.strokeColor,
                strokeWidth: el.strokeWidth,
                strokeStyle: el.strokeStyle,
                opacity: el.opacity
            ))
        }
        return result
    }

    // MARK: Diamond

    private static func generateDiamond(_ el: ExcalidrawElement, rng: inout SeededRNG) -> [SketchPrimitive] {
        let box = ElementGeometry.boundingBox(of: el)
        let top = SketchPoint(x: Double(box.midX), y: Double(box.minY))
        let right = SketchPoint(x: Double(box.maxX), y: Double(box.midY))
        let bottom = SketchPoint(x: Double(box.midX), y: Double(box.maxY))
        let left = SketchPoint(x: Double(box.minX), y: Double(box.midY))
        let vertices = [top, right, bottom, left]

        let fillPoly = el.roundness != nil
            ? roundedPolygon(vertices, cornerFraction: 0.14, segmentsPerCorner: 5)
            : vertices

        var result = generateFill(for: el, polygon: fillPoly, rng: &rng)
        let roughness = max(0, el.roughness)
        let passes = roughness > 0.05 ? 2 : 1

        if el.roundness != nil {
            for pass in 0..<passes {
                let scale = roughness * (pass == 0 ? 1.0 : 0.75)
                let pts = perturbClosedLoop(fillPoly, roughness: scale, rng: &rng)
                result.append(.strokePolyline(
                    points: pts,
                    closed: true,
                    color: el.strokeColor,
                    strokeWidth: el.strokeWidth,
                    strokeStyle: el.strokeStyle,
                    opacity: el.opacity
                ))
            }
        } else {
            for pass in 0..<passes {
                let scale = roughness * (pass == 0 ? 1.0 : 0.85)
                if scale <= 0.05 {
                    result.append(.strokePolyline(
                        points: vertices,
                        closed: true,
                        color: el.strokeColor,
                        strokeWidth: el.strokeWidth,
                        strokeStyle: el.strokeStyle,
                        opacity: el.opacity
                    ))
                } else {
                    for i in 0..<4 {
                        let seg = sketchySegment(from: vertices[i], to: vertices[(i + 1) % 4], roughness: scale, rng: &rng)
                        result.append(.strokePolyline(
                            points: seg,
                            closed: false,
                            color: el.strokeColor,
                            strokeWidth: el.strokeWidth,
                            strokeStyle: el.strokeStyle,
                            opacity: el.opacity
                        ))
                    }
                }
            }
        }
        return result
    }

    // MARK: Line & Arrow

    private static func generateLinear(
        _ el: ExcalidrawElement,
        withArrowheads: Bool,
        rng: inout SeededRNG
    ) -> [SketchPrimitive] {
        let scenePts: [SketchPoint]
        if let packed = el.packedPoints, !packed.isEmpty {
            scenePts = packed.map { SketchPoint(x: el.x + $0.x, y: el.y + $0.y) }
        } else {
            scenePts = [
                SketchPoint(x: el.x, y: el.y),
                SketchPoint(x: el.x + el.width, y: el.y + el.height)
            ]
        }
        guard scenePts.count >= 2 else { return [] }

        var result: [SketchPrimitive] = []
        let isClosed = !withArrowheads && scenePts.count >= 3 &&
            hypot(scenePts[0].x - scenePts[scenePts.count - 1].x,
                  scenePts[0].y - scenePts[scenePts.count - 1].y) < 1.0

        let pathPoints: [SketchPoint]
        if el.roundness != nil && el.elbowed != true && scenePts.count >= 3 {
            pathPoints = smoothSpline(scenePts, subdivisions: 8)
        } else {
            pathPoints = scenePts
        }

        if isClosed && !ElementGeometry.isTransparent(el.backgroundColor) {
            result.append(contentsOf: generateFill(for: el, polygon: pathPoints, rng: &rng))
        }

        let roughness = max(0, el.roughness)
        let passes = roughness > 0.05 ? 2 : 1
        for pass in 0..<passes {
            let scale = roughness * (pass == 0 ? 1.0 : 0.75)
            if scale <= 0.05 {
                result.append(.strokePolyline(
                    points: pathPoints,
                    closed: isClosed,
                    color: el.strokeColor,
                    strokeWidth: el.strokeWidth,
                    strokeStyle: el.strokeStyle,
                    opacity: el.opacity
                ))
            } else if pathPoints.count == 2 {
                let seg = sketchySegment(from: pathPoints[0], to: pathPoints[1], roughness: scale, rng: &rng)
                result.append(.strokePolyline(
                    points: seg,
                    closed: false,
                    color: el.strokeColor,
                    strokeWidth: el.strokeWidth,
                    strokeStyle: el.strokeStyle,
                    opacity: el.opacity
                ))
            } else {
                let jittered = perturbOpenPolyline(pathPoints, roughness: scale, rng: &rng)
                result.append(.strokePolyline(
                    points: jittered,
                    closed: isClosed,
                    color: el.strokeColor,
                    strokeWidth: el.strokeWidth,
                    strokeStyle: el.strokeStyle,
                    opacity: el.opacity
                ))
            }
        }

        if withArrowheads {
            if let endHead = el.endArrowhead, !endHead.isEmpty, pathPoints.count >= 2 {
                let tip = pathPoints[pathPoints.count - 1]
                let prev = pathPoints[pathPoints.count - 2]
                result.append(contentsOf: generateArrowhead(
                    kind: endHead,
                    tip: tip,
                    from: prev,
                    color: el.strokeColor,
                    strokeWidth: el.strokeWidth,
                    opacity: el.opacity
                ))
            }
            if let startHead = el.startArrowhead, !startHead.isEmpty, pathPoints.count >= 2 {
                let tip = pathPoints[0]
                let prev = pathPoints[1]
                result.append(contentsOf: generateArrowhead(
                    kind: startHead,
                    tip: tip,
                    from: prev,
                    color: el.strokeColor,
                    strokeWidth: el.strokeWidth,
                    opacity: el.opacity
                ))
            }
        }

        return result
    }

    private static func generateArrowhead(
        kind: String,
        tip: SketchPoint,
        from prev: SketchPoint,
        color: String,
        strokeWidth: Double,
        opacity: Double
    ) -> [SketchPrimitive] {
        let dx = tip.x - prev.x
        let dy = tip.y - prev.y
        let len = hypot(dx, dy)
        guard len > 1e-6 else { return [] }
        let angle = atan2(dy, dx)
        let size = max(12.0, strokeWidth * 5.0 + 6.0)

        switch kind.lowercased() {
        case "bar":
            let half = size * 0.55
            let nx = -sin(angle) * half
            let ny = cos(angle) * half
            return [.strokePolyline(
                points: [
                    SketchPoint(x: tip.x + nx, y: tip.y + ny),
                    SketchPoint(x: tip.x - nx, y: tip.y - ny)
                ],
                closed: false,
                color: color,
                strokeWidth: strokeWidth,
                strokeStyle: StrokeStyle.solid.rawValue,
                opacity: opacity
            )]

        case "dot", "circle", "circle_outline":
            let r = size * 0.35
            let cx = tip.x - cos(angle) * r
            let cy = tip.y - sin(angle) * r
            var pts: [SketchPoint] = []
            for i in 0..<16 {
                let t = (Double(i) / 16.0) * Double.pi * 2.0
                pts.append(SketchPoint(x: cx + cos(t) * r, y: cy + sin(t) * r))
            }
            if kind.lowercased() == "circle_outline" {
                return [.strokePolyline(
                    points: pts,
                    closed: true,
                    color: color,
                    strokeWidth: strokeWidth,
                    strokeStyle: StrokeStyle.solid.rawValue,
                    opacity: opacity
                )]
            }
            return [
                .fillPolygon(points: pts, color: color, opacity: opacity),
                .strokePolyline(points: pts, closed: true, color: color, strokeWidth: strokeWidth, strokeStyle: StrokeStyle.solid.rawValue, opacity: opacity)
            ]

        case "diamond", "diamond_outline":
            let halfLen = size * 0.55
            let halfWid = size * 0.36
            let ux = cos(angle), uy = sin(angle)
            let nx = -uy, ny = ux
            let p0 = tip
            let p1 = SketchPoint(x: tip.x - ux * halfLen + nx * halfWid, y: tip.y - uy * halfLen + ny * halfWid)
            let p2 = SketchPoint(x: tip.x - ux * halfLen * 2.0, y: tip.y - uy * halfLen * 2.0)
            let p3 = SketchPoint(x: tip.x - ux * halfLen - nx * halfWid, y: tip.y - uy * halfLen - ny * halfWid)
            let poly = [p0, p1, p2, p3]
            if kind.lowercased() == "diamond_outline" {
                return [.strokePolyline(points: poly, closed: true, color: color, strokeWidth: strokeWidth, strokeStyle: StrokeStyle.solid.rawValue, opacity: opacity)]
            }
            return [
                .fillPolygon(points: poly, color: color, opacity: opacity),
                .strokePolyline(points: poly, closed: true, color: color, strokeWidth: strokeWidth, strokeStyle: StrokeStyle.solid.rawValue, opacity: opacity)
            ]

        case "triangle", "triangle_outline":
            let spread = 0.45
            let left = SketchPoint(
                x: tip.x - cos(angle - spread) * size,
                y: tip.y - sin(angle - spread) * size
            )
            let right = SketchPoint(
                x: tip.x - cos(angle + spread) * size,
                y: tip.y - sin(angle + spread) * size
            )
            let poly = [tip, left, right]
            if kind.lowercased() == "triangle_outline" {
                return [.strokePolyline(points: poly, closed: true, color: color, strokeWidth: strokeWidth, strokeStyle: StrokeStyle.solid.rawValue, opacity: opacity)]
            }
            return [
                .fillPolygon(points: poly, color: color, opacity: opacity),
                .strokePolyline(points: poly, closed: true, color: color, strokeWidth: strokeWidth, strokeStyle: StrokeStyle.solid.rawValue, opacity: opacity)
            ]

        default:
            // Classic Excalidraw open V arrow
            let spread = 0.48
            let left = SketchPoint(
                x: tip.x - cos(angle - spread) * size,
                y: tip.y - sin(angle - spread) * size
            )
            let right = SketchPoint(
                x: tip.x - cos(angle + spread) * size,
                y: tip.y - sin(angle + spread) * size
            )
            return [.strokePolyline(
                points: [left, tip, right],
                closed: false,
                color: color,
                strokeWidth: strokeWidth,
                strokeStyle: StrokeStyle.solid.rawValue,
                opacity: opacity
            )]
        }
    }

    // MARK: Freedraw

    private static func generateFreedraw(_ el: ExcalidrawElement) -> [SketchPrimitive] {
        guard let packed = el.packedPoints, !packed.isEmpty else { return [] }
        let scenePts: [SketchPoint] = packed.map { SketchPoint(x: el.x + $0.x, y: el.y + $0.y) }
        guard !scenePts.isEmpty else { return [] }

        let baseWidth = max(1.0, el.strokeWidth * 1.8)
        let pressures = el.pressures ?? []
        let simulate = (el.simulatePressure ?? true) || pressures.count != scenePts.count

        if scenePts.count == 1 {
            let p = pressures.first.map { min(max($0, 0.0), 1.0) } ?? 0.5
            let w = baseWidth * (0.35 + 0.9 * p)
            let pt = scenePts[0]
            return [.variableWidthStroke(
                samples: [
                    PressureSample(point: pt, width: w),
                    PressureSample(point: SketchPoint(x: pt.x + 0.1, y: pt.y), width: w)
                ],
                color: el.strokeColor,
                opacity: el.opacity
            )]
        }

        var samples: [PressureSample] = []
        samples.reserveCapacity(scenePts.count)
        var runningPressure = 0.5

        for i in 0..<scenePts.count {
            let p: Double
            if !simulate {
                p = min(max(pressures[i], 0.0), 1.0)
            } else {
                let prev = scenePts[max(i - 1, 0)]
                let cur = scenePts[i]
                let dist = hypot(cur.x - prev.x, cur.y - prev.y)
                let speedFactor = min(dist / 24.0, 1.0)
                let targetP = 0.85 - speedFactor * 0.5
                runningPressure = runningPressure * 0.65 + targetP * 0.35
                p = runningPressure
            }

            // Gentle end tapers for organic pen ink look.
            var taper = 1.0
            if scenePts.count >= 4 {
                if i == 0 || i == scenePts.count - 1 {
                    taper = 0.55
                } else if i == 1 || i == scenePts.count - 2 {
                    taper = 0.85
                }
            }
            let width = max(0.75, baseWidth * (0.35 + 0.9 * p) * taper)
            samples.append(PressureSample(point: scenePts[i], width: width))
        }

        return [.variableWidthStroke(
            samples: samples,
            color: el.strokeColor,
            opacity: el.opacity
        )]
    }

    // MARK: Fill Generation (Solid, Hachure, Cross-Hatch, Zigzag)

    private static func generateFill(
        for el: ExcalidrawElement,
        polygon: [SketchPoint],
        rng: inout SeededRNG
    ) -> [SketchPrimitive] {
        guard !ElementGeometry.isTransparent(el.backgroundColor), polygon.count >= 3 else {
            return []
        }

        switch el.fillStyle.lowercased() {
        case "hachure":
            return hachureLines(
                polygon: polygon,
                angleDegrees: -41.0,
                gap: max(4.5, el.strokeWidth * 4.0),
                roughness: el.roughness,
                color: el.backgroundColor,
                strokeWidth: max(1.0, el.strokeWidth * 0.75),
                opacity: el.opacity,
                zigzag: false,
                rng: &rng
            )

        case "cross-hatch":
            let gap = max(5.0, el.strokeWidth * 4.2)
            let w = max(1.0, el.strokeWidth * 0.7)
            var lines = hachureLines(
                polygon: polygon,
                angleDegrees: -41.0,
                gap: gap,
                roughness: el.roughness,
                color: el.backgroundColor,
                strokeWidth: w,
                opacity: el.opacity,
                zigzag: false,
                rng: &rng
            )
            lines.append(contentsOf: hachureLines(
                polygon: polygon,
                angleDegrees: 49.0,
                gap: gap,
                roughness: el.roughness,
                color: el.backgroundColor,
                strokeWidth: w,
                opacity: el.opacity,
                zigzag: false,
                rng: &rng
            ))
            return lines

        case "zigzag":
            return hachureLines(
                polygon: polygon,
                angleDegrees: -41.0,
                gap: max(5.0, el.strokeWidth * 4.2),
                roughness: el.roughness,
                color: el.backgroundColor,
                strokeWidth: max(1.0, el.strokeWidth * 0.8),
                opacity: el.opacity,
                zigzag: true,
                rng: &rng
            )

        default:
            return [.fillPolygon(points: polygon, color: el.backgroundColor, opacity: el.opacity)]
        }
    }

    private static func hachureLines(
        polygon: [SketchPoint],
        angleDegrees: Double,
        gap: Double,
        roughness: Double,
        color: String,
        strokeWidth: Double,
        opacity: Double,
        zigzag: Bool,
        rng: inout SeededRNG
    ) -> [SketchPrimitive] {
        let rad = angleDegrees * Double.pi / 180.0
        let cosA = cos(rad)
        let sinA = sin(rad)

        // Rotate polygon into horizontal scanline space.
        let rotated = polygon.map { pt in
            SketchPoint(x: pt.x * cosA + pt.y * sinA, y: -pt.x * sinA + pt.y * cosA)
        }
        guard let minY = rotated.map(\.y).min(),
              let maxY = rotated.map(\.y).max(),
              maxY - minY > 1.0 else {
            return []
        }

        let step = max(gap, 2.5)
        var segments: [(SketchPoint, SketchPoint)] = []
        var y = minY + step * 0.5
        while y < maxY {
            var xs: [Double] = []
            let count = rotated.count
            for i in 0..<count {
                let p1 = rotated[i]
                let p2 = rotated[(i + 1) % count]
                if (p1.y <= y && p2.y > y) || (p2.y <= y && p1.y > y) {
                    let t = (y - p1.y) / (p2.y - p1.y)
                    xs.append(p1.x + t * (p2.x - p1.x))
                }
            }
            xs.sort()
            var idx = 0
            while idx + 1 < xs.count {
                let x1 = xs[idx]
                let x2 = xs[idx + 1]
                if x2 - x1 > 0.5 {
                    let s1 = SketchPoint(x: x1 * cosA - y * sinA, y: x1 * sinA + y * cosA)
                    let s2 = SketchPoint(x: x2 * cosA - y * sinA, y: x2 * sinA + y * cosA)
                    segments.append((s1, s2))
                }
                idx += 2
            }
            y += step
        }

        guard !segments.isEmpty else { return [] }

        if zigzag {
            var pts: [SketchPoint] = []
            for (idx, seg) in segments.enumerated() {
                if idx.isMultiple(of: 2) {
                    pts.append(seg.0)
                    pts.append(seg.1)
                } else {
                    pts.append(seg.1)
                    pts.append(seg.0)
                }
            }
            return [.strokePolyline(
                points: pts,
                closed: false,
                color: color,
                strokeWidth: strokeWidth,
                strokeStyle: StrokeStyle.solid.rawValue,
                opacity: opacity
            )]
        }

        return segments.map { (a, b) in
            let pts = roughness > 0.05
                ? sketchySegment(from: a, to: b, roughness: roughness * 0.5, rng: &rng)
                : [a, b]
            return .strokePolyline(
                points: pts,
                closed: false,
                color: color,
                strokeWidth: strokeWidth,
                strokeStyle: StrokeStyle.solid.rawValue,
                opacity: opacity
            )
        }
    }

    // MARK: Sketchy Curve & Polygon Helpers

    private static func cornerRadius(for el: ExcalidrawElement, width: Double, height: Double) -> Double {
        guard let roundness = el.roundness else { return 0 }
        let minDim = min(width, height)
        if let explicit = roundness.value {
            return min(explicit, minDim * 0.5)
        }
        switch roundness.type {
        case 3: // Adaptive radius matching Excalidraw default
            return min(minDim * 0.25, 32.0)
        case 2: // Proportional radius
            return minDim * 0.25
        default:
            return min(minDim * 0.15, 16.0)
        }
    }

    private static func roundedRectPolygon(
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        radius: Double,
        arcSegments: Int = 6
    ) -> [SketchPoint] {
        let r = min(radius, min(width, height) * 0.5)
        let corners: [(cx: Double, cy: Double, start: Double, end: Double)] = [
            (x + width - r, y + r, -Double.pi / 2, 0),
            (x + width - r, y + height - r, 0, Double.pi / 2),
            (x + r, y + height - r, Double.pi / 2, Double.pi),
            (x + r, y + r, Double.pi, Double.pi * 1.5)
        ]
        var pts: [SketchPoint] = []
        pts.reserveCapacity(4 * (arcSegments + 1))
        for corner in corners {
            for i in 0...arcSegments {
                let t = Double(i) / Double(arcSegments)
                let a = corner.start + t * (corner.end - corner.start)
                pts.append(SketchPoint(x: corner.cx + cos(a) * r, y: corner.cy + sin(a) * r))
            }
        }
        return pts
    }

    private static func roundedPolygon(
        _ vertices: [SketchPoint],
        cornerFraction: Double,
        segmentsPerCorner: Int
    ) -> [SketchPoint] {
        let n = vertices.count
        guard n >= 3 else { return vertices }
        var pts: [SketchPoint] = []
        for i in 0..<n {
            let prev = vertices[(i + n - 1) % n]
            let curr = vertices[i]
            let next = vertices[(i + 1) % n]
            let pIn = SketchPoint(
                x: curr.x + (prev.x - curr.x) * cornerFraction,
                y: curr.y + (prev.y - curr.y) * cornerFraction
            )
            let pOut = SketchPoint(
                x: curr.x + (next.x - curr.x) * cornerFraction,
                y: curr.y + (next.y - curr.y) * cornerFraction
            )
            for s in 0...segmentsPerCorner {
                let t = Double(s) / Double(segmentsPerCorner)
                let omt = 1.0 - t
                let x = omt * omt * pIn.x + 2.0 * omt * t * curr.x + t * t * pOut.x
                let y = omt * omt * pIn.y + 2.0 * omt * t * curr.y + t * t * pOut.y
                pts.append(SketchPoint(x: x, y: y))
            }
        }
        return pts
    }

    private static func sketchySegment(
        from a: SketchPoint,
        to b: SketchPoint,
        roughness: Double,
        rng: inout SeededRNG
    ) -> [SketchPoint] {
        let len = hypot(b.x - a.x, b.y - a.y)
        guard len > 0.5, roughness > 0.05 else {
            return [a, b]
        }

        let maxOffset = min(roughness * 1.4, len * 0.12)
        let bowing = roughness * 0.9
        let midBias = 0.5 + rng.nextSigned() * 0.12

        let start = SketchPoint(
            x: a.x + rng.nextSigned() * maxOffset * 0.65,
            y: a.y + rng.nextSigned() * maxOffset * 0.65
        )
        let end = SketchPoint(
            x: b.x + rng.nextSigned() * maxOffset * 0.65,
            y: b.y + rng.nextSigned() * maxOffset * 0.65
        )

        let nx = -(b.y - a.y) / len
        let ny = (b.x - a.x) / len
        let bowOffset = rng.nextSigned() * min(bowing * 1.6, len * 0.06)

        let cp1 = SketchPoint(
            x: a.x + (b.x - a.x) * (midBias * 0.5) + nx * bowOffset + rng.nextSigned() * maxOffset * 0.5,
            y: a.y + (b.y - a.y) * (midBias * 0.5) + ny * bowOffset + rng.nextSigned() * maxOffset * 0.5
        )
        let cp2 = SketchPoint(
            x: a.x + (b.x - a.x) * (midBias + (1.0 - midBias) * 0.5) + nx * bowOffset + rng.nextSigned() * maxOffset * 0.5,
            y: a.y + (b.y - a.y) * (midBias + (1.0 - midBias) * 0.5) + ny * bowOffset + rng.nextSigned() * maxOffset * 0.5
        )

        let subdivisions = min(max(Int(len / 24.0), 4), 20)
        var pts: [SketchPoint] = []
        pts.reserveCapacity(subdivisions + 1)
        for i in 0...subdivisions {
            let t = Double(i) / Double(subdivisions)
            let omt = 1.0 - t
            let x = omt * omt * omt * start.x +
                3.0 * omt * omt * t * cp1.x +
                3.0 * omt * t * t * cp2.x +
                t * t * t * end.x
            let y = omt * omt * omt * start.y +
                3.0 * omt * omt * t * cp1.y +
                3.0 * omt * t * t * cp2.y +
                t * t * t * end.y
            pts.append(SketchPoint(x: x, y: y))
        }
        return pts
    }

    private static func perturbClosedLoop(
        _ points: [SketchPoint],
        roughness: Double,
        rng: inout SeededRNG
    ) -> [SketchPoint] {
        guard roughness > 0.05 else { return points }
        let jitter = roughness * 0.75
        return points.map { pt in
            SketchPoint(
                x: pt.x + rng.nextSigned() * jitter,
                y: pt.y + rng.nextSigned() * jitter
            )
        }
    }

    private static func perturbOpenPolyline(
        _ points: [SketchPoint],
        roughness: Double,
        rng: inout SeededRNG
    ) -> [SketchPoint] {
        guard roughness > 0.05, points.count >= 2 else { return points }
        let jitter = roughness * 0.85
        return points.enumerated().map { idx, pt in
            let factor = (idx == 0 || idx == points.count - 1) ? 0.45 : 1.0
            return SketchPoint(
                x: pt.x + rng.nextSigned() * jitter * factor,
                y: pt.y + rng.nextSigned() * jitter * factor
            )
        }
    }

    /// Catmull-Rom spline interpolation for smooth curved multi-point lines and arrows.
    private static func smoothSpline(_ points: [SketchPoint], subdivisions: Int) -> [SketchPoint] {
        guard points.count >= 3 else { return points }
        var result: [SketchPoint] = []
        let n = points.count
        for i in 0..<(n - 1) {
            let p0 = points[max(i - 1, 0)]
            let p1 = points[i]
            let p2 = points[i + 1]
            let p3 = points[min(i + 2, n - 1)]
            let steps = max(subdivisions, 2)
            for s in 0..<steps {
                let t = Double(s) / Double(steps)
                let t2 = t * t
                let t3 = t2 * t
                let x = 0.5 * (
                    (2.0 * p1.x) +
                    (-p0.x + p2.x) * t +
                    (2.0 * p0.x - 5.0 * p1.x + 4.0 * p2.x - p3.x) * t2 +
                    (-p0.x + 3.0 * p1.x - 3.0 * p2.x + p3.x) * t3
                )
                let y = 0.5 * (
                    (2.0 * p1.y) +
                    (-p0.y + p2.y) * t +
                    (2.0 * p0.y - 5.0 * p1.y + 4.0 * p2.y - p3.y) * t2 +
                    (-p0.y + 3.0 * p1.y - 3.0 * p2.y + p3.y) * t3
                )
                result.append(SketchPoint(x: x, y: y))
            }
        }
        if let last = points.last {
            result.append(last)
        }
        return result
    }

    private static func rotatePrimitive(
        _ primitive: SketchPrimitive,
        around center: CGPoint,
        by angle: Double
    ) -> SketchPrimitive {
        switch primitive {
        case .fillPolygon(let pts, let color, let opacity):
            let rotated = pts.map { SketchPoint(ElementGeometry.rotate($0.cgPoint, around: center, by: angle)) }
            return .fillPolygon(points: rotated, color: color, opacity: opacity)

        case .strokePolyline(let pts, let closed, let color, let width, let style, let opacity):
            let rotated = pts.map { SketchPoint(ElementGeometry.rotate($0.cgPoint, around: center, by: angle)) }
            return .strokePolyline(
                points: rotated,
                closed: closed,
                color: color,
                strokeWidth: width,
                strokeStyle: style,
                opacity: opacity
            )

        case .variableWidthStroke(let samples, let color, let opacity):
            let rotated = samples.map {
                PressureSample(
                    point: SketchPoint(ElementGeometry.rotate($0.point.cgPoint, around: center, by: angle)),
                    width: $0.width
                )
            }
            return .variableWidthStroke(samples: rotated, color: color, opacity: opacity)
        }
    }
}
