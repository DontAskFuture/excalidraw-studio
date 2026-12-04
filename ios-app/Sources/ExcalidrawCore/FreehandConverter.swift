import Foundation
import CoreGraphics
import simd

// MARK: - FreehandPoint

/// A single raw or smoothed Apple Pencil / PencilKit input sample in scene coordinates.
public struct FreehandPoint: Equatable, Hashable, Codable, Sendable {
    public var x: Double
    public var y: Double
    public var pressure: Double
    public var timestamp: TimeInterval

    public init(
        x: Double,
        y: Double,
        pressure: Double = 0.5,
        timestamp: TimeInterval = 0
    ) {
        self.x = x
        self.y = y
        self.pressure = pressure
        self.timestamp = timestamp
    }

    public init(
        point: CGPoint,
        pressure: Double = 0.5,
        timestamp: TimeInterval = 0
    ) {
        self.x = Double(point.x)
        self.y = Double(point.y)
        self.pressure = pressure
        self.timestamp = timestamp
    }

    public var cgPoint: CGPoint {
        CGPoint(x: x, y: y)
    }
}

// MARK: - FreehandConverter

/// Converts high-frequency Apple Pencil / PencilKit point streams into compact, smooth
/// Excalidraw v2 `freedraw` elements and converts `freedraw` elements back into strokes.
public enum FreehandConverter {
    /// Removes consecutive near-duplicate samples (keeping single-point taps intact).
    public static func deduplicate(_ points: [FreehandPoint], minDistance: Double = 0.25) -> [FreehandPoint] {
        guard points.count > 1 else { return points }
        var result: [FreehandPoint] = [points[0]]
        result.reserveCapacity(points.count)
        for pt in points.dropFirst() {
            if let last = result.last, hypot(pt.x - last.x, pt.y - last.y) >= minDistance {
                result.append(pt)
            }
        }
        if let lastIn = points.last, let lastOut = result.last,
           hypot(lastIn.x - lastOut.x, lastIn.y - lastOut.y) > 1e-6,
           result.count > 1 {
            result[result.count - 1] = lastIn
        }
        return result
    }

    /// Applies weighted moving-average smoothing (preserving endpoints) to reduce stylus jitter.
    public static func smooth(_ points: [FreehandPoint], passes: Int = 1) -> [FreehandPoint] {
        guard points.count >= 3, passes > 0 else { return points }
        var current = points
        for _ in 0..<passes {
            var next = current
            for i in 1..<(current.count - 1) {
                let prev = current[i - 1]
                let cur = current[i]
                let after = current[i + 1]
                next[i] = FreehandPoint(
                    x: prev.x * 0.25 + cur.x * 0.5 + after.x * 0.25,
                    y: prev.y * 0.25 + cur.y * 0.5 + after.y * 0.25,
                    pressure: prev.pressure * 0.25 + cur.pressure * 0.5 + after.pressure * 0.25,
                    timestamp: cur.timestamp
                )
            }
            current = next
        }
        return current
    }

    /// Ramer-Douglas-Peucker polyline simplification preserving exact endpoints and pressures.
    public static func simplify(_ points: [FreehandPoint], epsilon: Double = 1.2) -> [FreehandPoint] {
        guard points.count > 2, epsilon > 0 else { return points }
        var keep = [Bool](repeating: false, count: points.count)
        keep[0] = true
        keep[points.count - 1] = true

        // Iterative stack avoids deep recursion on long 120Hz Apple Pencil strokes.
        var stack: [(Int, Int)] = [(0, points.count - 1)]
        while let (startIdx, endIdx) = stack.popLast() {
            guard endIdx - startIdx > 1 else { continue }
            let startPt = points[startIdx].cgPoint
            let endPt = points[endIdx].cgPoint

            var maxDist = 0.0
            var splitIdx = startIdx
            for i in (startIdx + 1)..<endIdx {
                let d = ElementGeometry.distanceToSegment(
                    point: points[i].cgPoint,
                    start: startPt,
                    end: endPt
                )
                if d > maxDist {
                    maxDist = d
                    splitIdx = i
                }
            }

            if maxDist > epsilon {
                keep[splitIdx] = true
                stack.append((startIdx, splitIdx))
                stack.append((splitIdx, endIdx))
            }
        }

        var output: [FreehandPoint] = []
        output.reserveCapacity(points.count)
        for (idx, pt) in points.enumerated() where keep[idx] {
            output.append(pt)
        }
        return output
    }

    /// Converts scene-space `FreehandPoint` samples into a normalized Excalidraw `freedraw` element.
    public static func toElement(
        points: [FreehandPoint],
        strokeColor: String = "#1e1e1e",
        strokeWidth: Double = 2.0,
        opacity: Double = 100.0,
        epsilon: Double = 1.2,
        smoothPasses: Int = 1,
        simulatePressure: Bool = false,
        id: String = UUID().uuidString,
        seed: Int = ExcalidrawElement.randomSeed()
    ) -> ExcalidrawElement? {
        guard !points.isEmpty else { return nil }

        let deduped = deduplicate(points)
        let smoothed = smoothPasses > 0 ? smooth(deduped, passes: smoothPasses) : deduped
        let processed = epsilon > 0 ? simplify(smoothed, epsilon: epsilon) : smoothed
        guard !processed.isEmpty else { return nil }

        var minX = Double.infinity
        var minY = Double.infinity
        var maxX = -Double.infinity
        var maxY = -Double.infinity
        for pt in processed {
            minX = min(minX, pt.x)
            minY = min(minY, pt.y)
            maxX = max(maxX, pt.x)
            maxY = max(maxY, pt.y)
        }

        var packed = ContiguousArray<SIMD2<Double>>()
        packed.reserveCapacity(processed.count)
        var pressures: [Double] = []
        pressures.reserveCapacity(processed.count)
        for pt in processed {
            packed.append(SIMD2<Double>(pt.x - minX, pt.y - minY))
            pressures.append(min(max(pt.pressure, 0.0), 1.0))
        }

        return ExcalidrawElement(
            id: id,
            type: .freedraw,
            x: minX,
            y: minY,
            width: max(maxX - minX, 0.0),
            height: max(maxY - minY, 0.0),
            strokeColor: strokeColor,
            backgroundColor: "transparent",
            fillStyle: FillStyle.solid.rawValue,
            strokeWidth: strokeWidth,
            strokeStyle: StrokeStyle.solid.rawValue,
            roughness: 0,
            opacity: opacity,
            roundness: nil,
            seed: seed,
            boundElements: [],
            packedPoints: packed,
            lastCommittedPoint: nil,
            pressures: pressures,
            simulatePressure: simulatePressure
        )
    }

    /// Converts an Excalidraw `freedraw` (or linear) element back into scene-space `FreehandPoint`s.
    public static func toPoints(from element: ExcalidrawElement) -> [FreehandPoint] {
        guard let rawPoints = element.packedPoints, !rawPoints.isEmpty else { return [] }
        let pressures = element.pressures ?? []
        var output: [FreehandPoint] = []
        output.reserveCapacity(rawPoints.count)
        for (idx, pair) in rawPoints.enumerated() {
            let pressure = idx < pressures.count ? min(max(pressures[idx], 0.0), 1.0) : 0.5
            output.append(FreehandPoint(
                x: element.x + pair.x,
                y: element.y + pair.y,
                pressure: pressure,
                timestamp: Double(idx) / 120.0
            ))
        }
        return output
    }
}
