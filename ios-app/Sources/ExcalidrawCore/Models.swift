import Foundation
import CoreGraphics
import simd

// MARK: - Dynamic Coding Key

public struct DynamicCodingKey: CodingKey, Hashable, Sendable {
    public var stringValue: String
    public var intValue: Int?

    public init?(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    public init?(intValue: Int) {
        self.stringValue = String(intValue)
        self.intValue = intValue
    }

    public init(_ string: String) {
        self.stringValue = string
        self.intValue = nil
    }
}

// MARK: - JSONValue

/// Arbitrary lossless JSON value for preserving unknown desktop/MCP Excalidraw keys.
public enum JSONValue: Codable, Equatable, Hashable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolVal = try? container.decode(Bool.self) {
            self = .bool(boolVal)
        } else if let intVal = try? container.decode(Int64.self) {
            self = .int(intVal)
        } else if let doubleVal = try? container.decode(Double.self) {
            self = .double(doubleVal)
        } else if let stringVal = try? container.decode(String.self) {
            self = .string(stringVal)
        } else if let arrayVal = try? container.decode([JSONValue].self) {
            self = .array(arrayVal)
        } else if let objectVal = try? container.decode([String: JSONValue].self) {
            self = .object(objectVal)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let v):
            try container.encode(v)
        case .int(let v):
            try container.encode(v)
        case .double(let v):
            try container.encode(v)
        case .string(let v):
            try container.encode(v)
        case .array(let v):
            try container.encode(v)
        case .object(let v):
            try container.encode(v)
        }
    }

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    public var boolValue: Bool? {
        if case .bool(let v) = self { return v }
        return nil
    }

    public var intValue: Int64? {
        switch self {
        case .int(let v): return v
        case .double(let v) where v.rounded() == v: return Int64(v)
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let v): return v
        case .int(let v): return Double(v)
        default: return nil
        }
    }

    public var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let v) = self { return v }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let v) = self { return v }
        return nil
    }
}

extension JSONValue: ExpressibleByNilLiteral {
    public init(nilLiteral: ()) { self = .null }
}

extension JSONValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension JSONValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int64) { self = .int(value) }
}

extension JSONValue: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) { self = .double(value) }
}

extension JSONValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
}

extension JSONValue: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
}

extension JSONValue: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(uniqueKeysWithValues: elements))
    }
}

// MARK: - Color Helper

public struct RGBAColor: Equatable, Hashable, Sendable {
    public var r: Double
    public var g: Double
    public var b: Double
    public var a: Double

    public init(r: Double, g: Double, b: Double, a: Double = 1.0) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    /// Parses `#rgb`, `#rgba`, `#rrggbb`, `#rrggbbaa`, or `"transparent"`.
    public init?(hex: String, opacity: Double = 100.0) {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let opacityScale = min(max(opacity / 100.0, 0.0), 1.0)
        if trimmed == "transparent" || trimmed == "none" || trimmed.isEmpty {
            self.init(r: 0, g: 0, b: 0, a: 0)
            return
        }
        let raw = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        let chars = Array(raw)
        var hexVal: UInt64 = 0
        guard Scanner(string: raw).scanHexInt64(&hexVal) else {
            return nil
        }

        switch chars.count {
        case 3:
            let r = Double((hexVal & 0xF00) >> 8) / 15.0
            let g = Double((hexVal & 0x0F0) >> 4) / 15.0
            let b = Double(hexVal & 0x00F) / 15.0
            self.init(r: r, g: g, b: b, a: opacityScale)
        case 4:
            let r = Double((hexVal & 0xF000) >> 12) / 15.0
            let g = Double((hexVal & 0x0F00) >> 8) / 15.0
            let b = Double((hexVal & 0x00F0) >> 4) / 15.0
            let a = Double(hexVal & 0x000F) / 15.0
            self.init(r: r, g: g, b: b, a: a * opacityScale)
        case 6:
            let r = Double((hexVal & 0xFF0000) >> 16) / 255.0
            let g = Double((hexVal & 0x00FF00) >> 8) / 255.0
            let b = Double(hexVal & 0x0000FF) / 255.0
            self.init(r: r, g: g, b: b, a: opacityScale)
        case 8:
            let r = Double((hexVal & 0xFF000000) >> 24) / 255.0
            let g = Double((hexVal & 0x00FF0000) >> 16) / 255.0
            let b = Double((hexVal & 0x0000FF00) >> 8) / 255.0
            let a = Double(hexVal & 0x000000FF) / 255.0
            self.init(r: r, g: g, b: b, a: a * opacityScale)
        default:
            return nil
        }
    }
}

// MARK: - Excalidraw Enums & Sub-models

public enum ElementType: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case rectangle
    case ellipse
    case diamond
    case arrow
    case line
    case freedraw
    case text
    case image
    case frame
}

public enum FillStyle: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case solid
    case hachure
    case crossHatch = "cross-hatch"
    case zigzag
}

public enum StrokeStyle: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case solid
    case dashed
    case dotted
}

public enum TextAlign: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case left
    case center
    case right
}

public enum VerticalAlign: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case top
    case middle
    case bottom
}

public enum ArrowheadType: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case arrow
    case bar
    case dot
    case triangle
    case triangleOutline = "triangle_outline"
    case circle
    case circleOutline = "circle_outline"
    case diamond
    case diamondOutline = "diamond_outline"
}

public struct BoundElement: Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var type: String

    public init(id: String, type: String) {
        self.id = id
        self.type = type
    }
}

public struct ElementBinding: Codable, Equatable, Hashable, Sendable {
    public var elementId: String
    public var focus: Double
    public var gap: Double
    public var fixedPoint: [Double]?
    public var mode: String?
    public var extraFields: [String: JSONValue]

    public init(
        elementId: String,
        focus: Double = 0,
        gap: Double = 6,
        fixedPoint: [Double]? = nil,
        mode: String? = nil,
        extraFields: [String: JSONValue] = [:]
    ) {
        self.elementId = elementId
        self.focus = focus
        self.gap = gap
        self.fixedPoint = fixedPoint
        self.mode = mode
        self.extraFields = extraFields
    }

    private static let knownKeys: Set<String> = [
        "elementId", "focus", "gap", "fixedPoint", "mode"
    ]

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: DynamicCodingKey.self)
        self.elementId = try c.decode(String.self, forKey: DynamicCodingKey("elementId"))
        self.focus = try c.decodeIfPresent(Double.self, forKey: DynamicCodingKey("focus")) ?? 0
        self.gap = try c.decodeIfPresent(Double.self, forKey: DynamicCodingKey("gap")) ?? 6
        self.fixedPoint = try c.decodeIfPresent([Double].self, forKey: DynamicCodingKey("fixedPoint"))
        self.mode = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("mode"))

        var extras: [String: JSONValue] = [:]
        for key in c.allKeys where !Self.knownKeys.contains(key.stringValue) {
            if let value = try? c.decode(JSONValue.self, forKey: key) {
                extras[key.stringValue] = value
            }
        }
        self.extraFields = extras
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: DynamicCodingKey.self)
        try c.encode(elementId, forKey: DynamicCodingKey("elementId"))
        try c.encode(focus, forKey: DynamicCodingKey("focus"))
        try c.encode(gap, forKey: DynamicCodingKey("gap"))
        if let fixedPoint {
            try c.encode(fixedPoint, forKey: DynamicCodingKey("fixedPoint"))
        } else {
            try c.encodeNil(forKey: DynamicCodingKey("fixedPoint"))
        }
        try c.encodeIfPresent(mode, forKey: DynamicCodingKey("mode"))
        for (k, v) in extraFields where !Self.knownKeys.contains(k) {
            try c.encode(v, forKey: DynamicCodingKey(k))
        }
    }
}

public struct Roundness: Codable, Equatable, Hashable, Sendable {
    public var type: Int
    public var value: Double?

    public init(type: Int, value: Double? = nil) {
        self.type = type
        self.value = value
    }

    public static let adaptive = Roundness(type: 3)
    public static let proportional = Roundness(type: 2)
}

// MARK: - ExcalidrawElement

public struct ExcalidrawElement: Codable, Equatable, Hashable, Identifiable, Sendable {
    // Common properties
    public var id: String
    public var type: ElementType
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public var angle: Double
    public var strokeColor: String
    public var backgroundColor: String
    public var fillStyle: String
    public var strokeWidth: Double
    public var strokeStyle: String
    public var roughness: Double
    public var opacity: Double
    public var groupIds: [String]
    public var frameId: String?
    public var index: String?
    public var roundness: Roundness?
    public var seed: Int
    public var version: Int
    public var versionNonce: Int
    public var isDeleted: Bool
    public var boundElements: [BoundElement]?
    public var updated: Int64
    public var link: String?
    public var locked: Bool

    // Text properties
    public var text: String?
    public var fontSize: Double?
    public var fontFamily: Int?
    public var textAlign: String?
    public var verticalAlign: String?
    public var containerId: String?
    public var originalText: String?
    public var autoResize: Bool?
    public var lineHeight: Double?

    // Linear / arrow / freedraw properties
    /// Contiguous packed 2D coordinate storage avoiding per-point heap `[Double]` allocations.
    public var packedPoints: ContiguousArray<SIMD2<Double>>?

    /// Backwards-compatible `[[Double]]` view backed by `packedPoints`.
    public var points: [[Double]]? {
        get {
            guard let packedPoints else { return nil }
            return packedPoints.map { [$0.x, $0.y] }
        }
        set {
            guard let newValue else {
                packedPoints = nil
                return
            }
            var contig = ContiguousArray<SIMD2<Double>>()
            contig.reserveCapacity(newValue.count)
            for pair in newValue where pair.count >= 2 {
                contig.append(SIMD2<Double>(pair[0], pair[1]))
            }
            packedPoints = contig
        }
    }
    public var lastCommittedPoint: [Double]?
    public var startBinding: ElementBinding?
    public var endBinding: ElementBinding?
    public var startArrowhead: String?
    public var endArrowhead: String?
    public var elbowed: Bool?

    // Freedraw properties
    public var pressures: [Double]?
    public var simulatePressure: Bool?

    // Image properties
    public var fileId: String?
    public var status: String?
    public var scale: [Double]?

    // Frame properties
    public var name: String?

    /// Preserves raw type string if a file contained a future/unknown Excalidraw element type.
    public var rawTypeOverride: String?

    /// Preserves any unknown JSON keys so desktop/MCP `.excalidraw` files round-trip losslessly.
    public var extraFields: [String: JSONValue]

    public static func currentTimestampMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000.0)
    }

    public static func randomSeed() -> Int {
        Int.random(in: 1...Int(Int32.max))
    }

    public init(
        id: String = UUID().uuidString,
        type: ElementType,
        x: Double = 0,
        y: Double = 0,
        width: Double = 0,
        height: Double = 0,
        angle: Double = 0,
        strokeColor: String = "#1e1e1e",
        backgroundColor: String = "transparent",
        fillStyle: String = FillStyle.solid.rawValue,
        strokeWidth: Double = 2,
        strokeStyle: String = StrokeStyle.solid.rawValue,
        roughness: Double = 1,
        opacity: Double = 100,
        groupIds: [String] = [],
        frameId: String? = nil,
        index: String? = nil,
        roundness: Roundness? = nil,
        seed: Int = ExcalidrawElement.randomSeed(),
        version: Int = 1,
        versionNonce: Int? = nil,
        isDeleted: Bool = false,
        boundElements: [BoundElement]? = [],
        updated: Int64 = ExcalidrawElement.currentTimestampMs(),
        link: String? = nil,
        locked: Bool = false,
        text: String? = nil,
        fontSize: Double? = nil,
        fontFamily: Int? = nil,
        textAlign: String? = nil,
        verticalAlign: String? = nil,
        containerId: String? = nil,
        originalText: String? = nil,
        autoResize: Bool? = nil,
        lineHeight: Double? = nil,
        points: [[Double]]? = nil,
        packedPoints: ContiguousArray<SIMD2<Double>>? = nil,
        lastCommittedPoint: [Double]? = nil,
        startBinding: ElementBinding? = nil,
        endBinding: ElementBinding? = nil,
        startArrowhead: String? = nil,
        endArrowhead: String? = nil,
        elbowed: Bool? = nil,
        pressures: [Double]? = nil,
        simulatePressure: Bool? = nil,
        fileId: String? = nil,
        status: String? = nil,
        scale: [Double]? = nil,
        name: String? = nil,
        rawTypeOverride: String? = nil,
        extraFields: [String: JSONValue] = [:]
    ) {
        self.id = id
        self.type = type
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.angle = angle
        self.strokeColor = strokeColor
        self.backgroundColor = backgroundColor
        self.fillStyle = fillStyle
        self.strokeWidth = strokeWidth
        self.strokeStyle = strokeStyle
        self.roughness = roughness
        self.opacity = opacity
        self.groupIds = groupIds
        self.frameId = frameId
        self.index = index
        self.roundness = roundness
        self.seed = seed
        self.version = version
        self.versionNonce = versionNonce ?? ((seed &+ 17) & 0x7FFF_FFFF)
        self.isDeleted = isDeleted
        self.boundElements = boundElements
        self.updated = updated
        self.link = link
        self.locked = locked
        self.text = text
        self.fontSize = fontSize
        self.fontFamily = fontFamily
        self.textAlign = textAlign
        self.verticalAlign = verticalAlign
        self.containerId = containerId
        self.originalText = originalText
        self.autoResize = autoResize
        self.lineHeight = lineHeight
        if let packedPoints {
            self.packedPoints = packedPoints
        } else if let points {
            var contig = ContiguousArray<SIMD2<Double>>()
            contig.reserveCapacity(points.count)
            for pair in points where pair.count >= 2 {
                contig.append(SIMD2<Double>(pair[0], pair[1]))
            }
            self.packedPoints = contig
        } else {
            self.packedPoints = nil
        }
        self.lastCommittedPoint = lastCommittedPoint
        self.startBinding = startBinding
        self.endBinding = endBinding
        self.startArrowhead = startArrowhead
        self.endArrowhead = endArrowhead
        self.elbowed = elbowed
        self.pressures = pressures
        self.simulatePressure = simulatePressure
        self.fileId = fileId
        self.status = status
        self.scale = scale
        self.name = name
        self.rawTypeOverride = rawTypeOverride
        self.extraFields = extraFields
    }

    public mutating func bumpVersion(nowMs: Int64 = ExcalidrawElement.currentTimestampMs()) {
        version &+= 1
        versionNonce = ((versionNonce &* 48271) &+ 17) & 0x7FFF_FFFF
        if versionNonce == 0 {
            versionNonce = 1
        }
        updated = nowMs
    }

    // MARK: Convenience Factories

    public static func makeRectangle(
        id: String = UUID().uuidString,
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        strokeColor: String = "#1e1e1e",
        backgroundColor: String = "transparent",
        fillStyle: String = FillStyle.solid.rawValue,
        strokeWidth: Double = 2,
        strokeStyle: String = StrokeStyle.solid.rawValue,
        roughness: Double = 1,
        opacity: Double = 100,
        roundness: Roundness? = .adaptive,
        seed: Int = ExcalidrawElement.randomSeed()
    ) -> ExcalidrawElement {
        ExcalidrawElement(
            id: id,
            type: .rectangle,
            x: x,
            y: y,
            width: width,
            height: height,
            strokeColor: strokeColor,
            backgroundColor: backgroundColor,
            fillStyle: fillStyle,
            strokeWidth: strokeWidth,
            strokeStyle: strokeStyle,
            roughness: roughness,
            opacity: opacity,
            roundness: roundness,
            seed: seed
        )
    }

    public static func makeEllipse(
        id: String = UUID().uuidString,
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        strokeColor: String = "#1e1e1e",
        backgroundColor: String = "transparent",
        fillStyle: String = FillStyle.solid.rawValue,
        strokeWidth: Double = 2,
        strokeStyle: String = StrokeStyle.solid.rawValue,
        roughness: Double = 1,
        opacity: Double = 100,
        seed: Int = ExcalidrawElement.randomSeed()
    ) -> ExcalidrawElement {
        ExcalidrawElement(
            id: id,
            type: .ellipse,
            x: x,
            y: y,
            width: width,
            height: height,
            strokeColor: strokeColor,
            backgroundColor: backgroundColor,
            fillStyle: fillStyle,
            strokeWidth: strokeWidth,
            strokeStyle: strokeStyle,
            roughness: roughness,
            opacity: opacity,
            roundness: nil,
            seed: seed
        )
    }

    public static func makeDiamond(
        id: String = UUID().uuidString,
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        strokeColor: String = "#1e1e1e",
        backgroundColor: String = "transparent",
        fillStyle: String = FillStyle.solid.rawValue,
        strokeWidth: Double = 2,
        strokeStyle: String = StrokeStyle.solid.rawValue,
        roughness: Double = 1,
        opacity: Double = 100,
        roundness: Roundness? = .proportional,
        seed: Int = ExcalidrawElement.randomSeed()
    ) -> ExcalidrawElement {
        ExcalidrawElement(
            id: id,
            type: .diamond,
            x: x,
            y: y,
            width: width,
            height: height,
            strokeColor: strokeColor,
            backgroundColor: backgroundColor,
            fillStyle: fillStyle,
            strokeWidth: strokeWidth,
            strokeStyle: strokeStyle,
            roughness: roughness,
            opacity: opacity,
            roundness: roundness,
            seed: seed
        )
    }

    public static func makeLine(
        id: String = UUID().uuidString,
        x: Double,
        y: Double,
        points: [[Double]],
        strokeColor: String = "#1e1e1e",
        backgroundColor: String = "transparent",
        strokeWidth: Double = 2,
        strokeStyle: String = StrokeStyle.solid.rawValue,
        roughness: Double = 1,
        opacity: Double = 100,
        roundness: Roundness? = .proportional,
        seed: Int = ExcalidrawElement.randomSeed()
    ) -> ExcalidrawElement {
        let (w, h) = Self.pointsExtent(points)
        return ExcalidrawElement(
            id: id,
            type: .line,
            x: x,
            y: y,
            width: w,
            height: h,
            strokeColor: strokeColor,
            backgroundColor: backgroundColor,
            strokeWidth: strokeWidth,
            strokeStyle: strokeStyle,
            roughness: roughness,
            opacity: opacity,
            roundness: roundness,
            seed: seed,
            points: points,
            startArrowhead: nil,
            endArrowhead: nil
        )
    }

    public static func makeArrow(
        id: String = UUID().uuidString,
        x: Double,
        y: Double,
        points: [[Double]],
        strokeColor: String = "#1e1e1e",
        strokeWidth: Double = 2,
        strokeStyle: String = StrokeStyle.solid.rawValue,
        roughness: Double = 1,
        opacity: Double = 100,
        startBinding: ElementBinding? = nil,
        endBinding: ElementBinding? = nil,
        startArrowhead: String? = nil,
        endArrowhead: String? = ArrowheadType.arrow.rawValue,
        elbowed: Bool = false,
        roundness: Roundness? = .proportional,
        seed: Int = ExcalidrawElement.randomSeed()
    ) -> ExcalidrawElement {
        let (w, h) = Self.pointsExtent(points)
        return ExcalidrawElement(
            id: id,
            type: .arrow,
            x: x,
            y: y,
            width: max(w, 1.0),
            height: h,
            strokeColor: strokeColor,
            backgroundColor: "transparent",
            strokeWidth: strokeWidth,
            strokeStyle: strokeStyle,
            roughness: roughness,
            opacity: opacity,
            roundness: roundness,
            seed: seed,
            points: points,
            startBinding: startBinding,
            endBinding: endBinding,
            startArrowhead: startArrowhead,
            endArrowhead: endArrowhead,
            elbowed: elbowed
        )
    }

    public static func makeText(
        id: String = UUID().uuidString,
        text: String,
        x: Double,
        y: Double,
        width: Double? = nil,
        height: Double? = nil,
        strokeColor: String = "#1e1e1e",
        fontSize: Double = 20,
        fontFamily: Int = 5,
        textAlign: String = TextAlign.left.rawValue,
        verticalAlign: String = VerticalAlign.top.rawValue,
        containerId: String? = nil,
        opacity: Double = 100,
        seed: Int = ExcalidrawElement.randomSeed()
    ) -> ExcalidrawElement {
        let measured = Self.estimateTextSize(text: text, fontSize: fontSize)
        return ExcalidrawElement(
            id: id,
            type: .text,
            x: x,
            y: y,
            width: width ?? measured.width,
            height: height ?? measured.height,
            strokeColor: strokeColor,
            backgroundColor: "transparent",
            strokeWidth: 2,
            strokeStyle: StrokeStyle.solid.rawValue,
            roughness: 1,
            opacity: opacity,
            roundness: nil,
            seed: seed,
            boundElements: nil,
            text: text,
            fontSize: fontSize,
            fontFamily: fontFamily,
            textAlign: textAlign,
            verticalAlign: verticalAlign,
            containerId: containerId,
            originalText: text,
            autoResize: true,
            lineHeight: 1.25
        )
    }

    public static func makeFrame(
        id: String = UUID().uuidString,
        name: String? = nil,
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        strokeColor: String = "#bbb",
        backgroundColor: String = "transparent",
        seed: Int = ExcalidrawElement.randomSeed()
    ) -> ExcalidrawElement {
        ExcalidrawElement(
            id: id,
            type: .frame,
            x: x,
            y: y,
            width: width,
            height: height,
            strokeColor: strokeColor,
            backgroundColor: backgroundColor,
            roughness: 0,
            roundness: nil,
            seed: seed,
            name: name
        )
    }

    /// Estimates text dimensions matching `rust-server/src/diagram.rs` `measure_text`.
    public static func estimateTextSize(text: String, fontSize: Double, lineHeight: Double = 1.25) -> CGSize {
        let lines = text.isEmpty ? [""] : text.components(separatedBy: "\n")
        let maxChars = max(lines.map(\.count).max() ?? 1, 1)
        let width = max(Double(maxChars) * fontSize * 0.60, 24.0)
        let height = max(Double(lines.count) * fontSize * lineHeight, fontSize * lineHeight)
        return CGSize(width: width, height: height)
    }

    private static func pointsExtent(_ points: [[Double]]) -> (Double, Double) {
        guard !points.isEmpty else { return (0, 0) }
        var minX = Double.infinity
        var minY = Double.infinity
        var maxX = -Double.infinity
        var maxY = -Double.infinity
        for pt in points where pt.count >= 2 {
            minX = min(minX, pt[0])
            minY = min(minY, pt[1])
            maxX = max(maxX, pt[0])
            maxY = max(maxY, pt[1])
        }
        guard minX.isFinite else { return (0, 0) }
        return (maxX - minX, maxY - minY)
    }

    // MARK: Lossless Codable

    private static let knownKeys: Set<String> = [
        "id", "type", "x", "y", "width", "height", "angle",
        "strokeColor", "backgroundColor", "fillStyle", "strokeWidth",
        "strokeStyle", "roughness", "opacity", "groupIds", "frameId",
        "index", "roundness", "seed", "version", "versionNonce",
        "isDeleted", "boundElements", "updated", "link", "locked",
        "text", "fontSize", "fontFamily", "textAlign", "verticalAlign",
        "containerId", "originalText", "autoResize", "lineHeight",
        "points", "lastCommittedPoint", "startBinding", "endBinding",
        "startArrowhead", "endArrowhead", "elbowed",
        "pressures", "simulatePressure",
        "fileId", "status", "scale",
        "name"
    ]

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: DynamicCodingKey.self)

        self.id = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("id")) ?? UUID().uuidString
        let rawType = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("type")) ?? "rectangle"
        if let knownType = ElementType(rawValue: rawType) {
            self.type = knownType
            self.rawTypeOverride = nil
        } else {
            self.type = .rectangle
            self.rawTypeOverride = rawType
        }

        self.x = try c.decodeIfPresent(Double.self, forKey: DynamicCodingKey("x")) ?? 0
        self.y = try c.decodeIfPresent(Double.self, forKey: DynamicCodingKey("y")) ?? 0
        self.width = try c.decodeIfPresent(Double.self, forKey: DynamicCodingKey("width")) ?? 0
        self.height = try c.decodeIfPresent(Double.self, forKey: DynamicCodingKey("height")) ?? 0
        self.angle = try c.decodeIfPresent(Double.self, forKey: DynamicCodingKey("angle")) ?? 0
        self.strokeColor = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("strokeColor")) ?? "#1e1e1e"
        self.backgroundColor = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("backgroundColor")) ?? "transparent"
        self.fillStyle = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("fillStyle")) ?? FillStyle.solid.rawValue
        self.strokeWidth = try c.decodeIfPresent(Double.self, forKey: DynamicCodingKey("strokeWidth")) ?? 2
        self.strokeStyle = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("strokeStyle")) ?? StrokeStyle.solid.rawValue
        self.roughness = try c.decodeIfPresent(Double.self, forKey: DynamicCodingKey("roughness")) ?? 1
        self.opacity = try c.decodeIfPresent(Double.self, forKey: DynamicCodingKey("opacity")) ?? 100
        self.groupIds = try c.decodeIfPresent([String].self, forKey: DynamicCodingKey("groupIds")) ?? []
        self.frameId = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("frameId"))
        self.index = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("index"))
        self.roundness = try c.decodeIfPresent(Roundness.self, forKey: DynamicCodingKey("roundness"))
        let decodedSeed = try c.decodeIfPresent(Int.self, forKey: DynamicCodingKey("seed")) ?? 1
        self.seed = decodedSeed
        self.version = try c.decodeIfPresent(Int.self, forKey: DynamicCodingKey("version")) ?? 1
        self.versionNonce = try c.decodeIfPresent(Int.self, forKey: DynamicCodingKey("versionNonce")) ?? ((decodedSeed &+ 17) & 0x7FFF_FFFF)
        self.isDeleted = try c.decodeIfPresent(Bool.self, forKey: DynamicCodingKey("isDeleted")) ?? false
        self.boundElements = try c.decodeIfPresent([BoundElement].self, forKey: DynamicCodingKey("boundElements"))
        self.updated = try c.decodeIfPresent(Int64.self, forKey: DynamicCodingKey("updated")) ?? 0
        self.link = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("link"))
        self.locked = try c.decodeIfPresent(Bool.self, forKey: DynamicCodingKey("locked")) ?? false

        self.text = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("text"))
        self.fontSize = try c.decodeIfPresent(Double.self, forKey: DynamicCodingKey("fontSize"))
        self.fontFamily = try c.decodeIfPresent(Int.self, forKey: DynamicCodingKey("fontFamily"))
        self.textAlign = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("textAlign"))
        self.verticalAlign = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("verticalAlign"))
        self.containerId = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("containerId"))
        self.originalText = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("originalText"))
        self.autoResize = try c.decodeIfPresent(Bool.self, forKey: DynamicCodingKey("autoResize"))
        self.lineHeight = try c.decodeIfPresent(Double.self, forKey: DynamicCodingKey("lineHeight"))

        if c.contains(DynamicCodingKey("points")),
           (try? c.decodeNil(forKey: DynamicCodingKey("points"))) != true,
           var ptsArray = try? c.nestedUnkeyedContainer(forKey: DynamicCodingKey("points")) {
            var contig = ContiguousArray<SIMD2<Double>>()
            if let count = ptsArray.count {
                contig.reserveCapacity(count)
            }
            while !ptsArray.isAtEnd {
                if var pair = try? ptsArray.nestedUnkeyedContainer(),
                   let px = try? pair.decode(Double.self),
                   let py = try? pair.decode(Double.self) {
                    while !pair.isAtEnd {
                        _ = try? pair.decode(JSONValue.self)
                    }
                    contig.append(SIMD2<Double>(px, py))
                } else {
                    _ = try? ptsArray.decode(JSONValue.self)
                }
            }
            self.packedPoints = contig
        } else {
            self.packedPoints = nil
        }
        self.lastCommittedPoint = try c.decodeIfPresent([Double].self, forKey: DynamicCodingKey("lastCommittedPoint"))
        self.startBinding = try c.decodeIfPresent(ElementBinding.self, forKey: DynamicCodingKey("startBinding"))
        self.endBinding = try c.decodeIfPresent(ElementBinding.self, forKey: DynamicCodingKey("endBinding"))
        self.startArrowhead = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("startArrowhead"))
        self.endArrowhead = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("endArrowhead"))
        self.elbowed = try c.decodeIfPresent(Bool.self, forKey: DynamicCodingKey("elbowed"))

        self.pressures = try c.decodeIfPresent([Double].self, forKey: DynamicCodingKey("pressures"))
        self.simulatePressure = try c.decodeIfPresent(Bool.self, forKey: DynamicCodingKey("simulatePressure"))

        self.fileId = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("fileId"))
        self.status = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("status"))
        self.scale = try c.decodeIfPresent([Double].self, forKey: DynamicCodingKey("scale"))

        self.name = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("name"))

        var extras: [String: JSONValue] = [:]
        for key in c.allKeys where !Self.knownKeys.contains(key.stringValue) {
            if let value = try? c.decode(JSONValue.self, forKey: key) {
                extras[key.stringValue] = value
            }
        }
        self.extraFields = extras
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: DynamicCodingKey.self)

        try c.encode(id, forKey: DynamicCodingKey("id"))
        try c.encode(rawTypeOverride ?? type.rawValue, forKey: DynamicCodingKey("type"))
        try c.encode(x, forKey: DynamicCodingKey("x"))
        try c.encode(y, forKey: DynamicCodingKey("y"))
        try c.encode(width, forKey: DynamicCodingKey("width"))
        try c.encode(height, forKey: DynamicCodingKey("height"))
        try c.encode(angle, forKey: DynamicCodingKey("angle"))
        try c.encode(strokeColor, forKey: DynamicCodingKey("strokeColor"))
        try c.encode(backgroundColor, forKey: DynamicCodingKey("backgroundColor"))
        try c.encode(fillStyle, forKey: DynamicCodingKey("fillStyle"))
        try c.encode(strokeWidth, forKey: DynamicCodingKey("strokeWidth"))
        try c.encode(strokeStyle, forKey: DynamicCodingKey("strokeStyle"))
        try c.encode(roughness, forKey: DynamicCodingKey("roughness"))
        try c.encode(opacity, forKey: DynamicCodingKey("opacity"))
        try c.encode(groupIds, forKey: DynamicCodingKey("groupIds"))
        if let frameId {
            try c.encode(frameId, forKey: DynamicCodingKey("frameId"))
        } else {
            try c.encodeNil(forKey: DynamicCodingKey("frameId"))
        }
        if let index {
            try c.encode(index, forKey: DynamicCodingKey("index"))
        }
        if let roundness {
            try c.encode(roundness, forKey: DynamicCodingKey("roundness"))
        } else {
            try c.encodeNil(forKey: DynamicCodingKey("roundness"))
        }
        try c.encode(seed, forKey: DynamicCodingKey("seed"))
        try c.encode(version, forKey: DynamicCodingKey("version"))
        try c.encode(versionNonce, forKey: DynamicCodingKey("versionNonce"))
        try c.encode(isDeleted, forKey: DynamicCodingKey("isDeleted"))
        if let boundElements {
            try c.encode(boundElements, forKey: DynamicCodingKey("boundElements"))
        } else {
            try c.encodeNil(forKey: DynamicCodingKey("boundElements"))
        }
        try c.encode(updated, forKey: DynamicCodingKey("updated"))
        if let link {
            try c.encode(link, forKey: DynamicCodingKey("link"))
        } else {
            try c.encodeNil(forKey: DynamicCodingKey("link"))
        }
        try c.encode(locked, forKey: DynamicCodingKey("locked"))

        // Text fields
        if type == .text || text != nil {
            try c.encodeIfPresent(text, forKey: DynamicCodingKey("text"))
            try c.encodeIfPresent(fontSize, forKey: DynamicCodingKey("fontSize"))
            try c.encodeIfPresent(fontFamily, forKey: DynamicCodingKey("fontFamily"))
            try c.encodeIfPresent(textAlign, forKey: DynamicCodingKey("textAlign"))
            try c.encodeIfPresent(verticalAlign, forKey: DynamicCodingKey("verticalAlign"))
            if let containerId {
                try c.encode(containerId, forKey: DynamicCodingKey("containerId"))
            } else if type == .text {
                try c.encodeNil(forKey: DynamicCodingKey("containerId"))
            }
            try c.encodeIfPresent(originalText, forKey: DynamicCodingKey("originalText"))
            try c.encodeIfPresent(autoResize, forKey: DynamicCodingKey("autoResize"))
            try c.encodeIfPresent(lineHeight, forKey: DynamicCodingKey("lineHeight"))
        }

        // Linear / arrow / freedraw fields
        if type == .arrow || type == .line || type == .freedraw || packedPoints != nil {
            if let packedPoints {
                var outer = c.nestedUnkeyedContainer(forKey: DynamicCodingKey("points"))
                for pt in packedPoints {
                    var pair = outer.nestedUnkeyedContainer()
                    try pair.encode(pt.x)
                    try pair.encode(pt.y)
                }
            }
            if let lastCommittedPoint {
                try c.encode(lastCommittedPoint, forKey: DynamicCodingKey("lastCommittedPoint"))
            } else if type == .arrow || type == .line || type == .freedraw {
                try c.encodeNil(forKey: DynamicCodingKey("lastCommittedPoint"))
            }
        }
        if type == .arrow || type == .line || startBinding != nil || endBinding != nil || startArrowhead != nil || endArrowhead != nil {
            if let startBinding {
                try c.encode(startBinding, forKey: DynamicCodingKey("startBinding"))
            } else {
                try c.encodeNil(forKey: DynamicCodingKey("startBinding"))
            }
            if let endBinding {
                try c.encode(endBinding, forKey: DynamicCodingKey("endBinding"))
            } else {
                try c.encodeNil(forKey: DynamicCodingKey("endBinding"))
            }
            if let startArrowhead {
                try c.encode(startArrowhead, forKey: DynamicCodingKey("startArrowhead"))
            } else {
                try c.encodeNil(forKey: DynamicCodingKey("startArrowhead"))
            }
            if let endArrowhead {
                try c.encode(endArrowhead, forKey: DynamicCodingKey("endArrowhead"))
            } else {
                try c.encodeNil(forKey: DynamicCodingKey("endArrowhead"))
            }
            try c.encodeIfPresent(elbowed, forKey: DynamicCodingKey("elbowed"))
        }

        // Freedraw fields
        if type == .freedraw || pressures != nil || simulatePressure != nil {
            try c.encodeIfPresent(pressures, forKey: DynamicCodingKey("pressures"))
            try c.encodeIfPresent(simulatePressure, forKey: DynamicCodingKey("simulatePressure"))
        }

        // Image fields
        if type == .image || fileId != nil {
            try c.encodeIfPresent(fileId, forKey: DynamicCodingKey("fileId"))
            try c.encodeIfPresent(status, forKey: DynamicCodingKey("status"))
            try c.encodeIfPresent(scale, forKey: DynamicCodingKey("scale"))
        }

        // Frame fields
        if type == .frame || name != nil {
            if let name {
                try c.encode(name, forKey: DynamicCodingKey("name"))
            } else if type == .frame {
                try c.encodeNil(forKey: DynamicCodingKey("name"))
            }
        }

        // Lossless extra fields
        for (k, v) in extraFields where !Self.knownKeys.contains(k) {
            try c.encode(v, forKey: DynamicCodingKey(k))
        }
    }
}

// MARK: - ExcalidrawAppState

public struct AppStateZoom: Codable, Equatable, Hashable, Sendable {
    public var value: Double

    public init(value: Double = 1.0) {
        self.value = value
    }

    enum CodingKeys: String, CodingKey {
        case value
    }

    public init(from decoder: Decoder) throws {
        if let container = try? decoder.container(keyedBy: CodingKeys.self),
           let v = try? container.decode(Double.self, forKey: .value) {
            self.value = v
        } else {
            let single = try decoder.singleValueContainer()
            self.value = try single.decode(Double.self)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(value, forKey: .value)
    }
}

public struct ExcalidrawAppState: Codable, Equatable, Hashable, Sendable {
    public var viewBackgroundColor: String
    public var gridSize: Int?
    public var gridStep: Int?
    public var gridModeEnabled: Bool?
    public var scrollX: Double?
    public var scrollY: Double?
    public var zoom: AppStateZoom?
    public var theme: String?
    public var currentItemStrokeColor: String?
    public var currentItemBackgroundColor: String?
    public var currentItemFillStyle: String?
    public var currentItemStrokeWidth: Double?
    public var currentItemStrokeStyle: String?
    public var currentItemRoughness: Double?
    public var currentItemOpacity: Double?
    public var currentItemFontFamily: Int?
    public var currentItemFontSize: Double?

    /// Preserves all unknown appState fields losslessly.
    public var extraFields: [String: JSONValue]

    public init(
        viewBackgroundColor: String = "#ffffff",
        gridSize: Int? = nil,
        gridStep: Int? = nil,
        gridModeEnabled: Bool? = nil,
        scrollX: Double? = nil,
        scrollY: Double? = nil,
        zoom: AppStateZoom? = nil,
        theme: String? = nil,
        currentItemStrokeColor: String? = nil,
        currentItemBackgroundColor: String? = nil,
        currentItemFillStyle: String? = nil,
        currentItemStrokeWidth: Double? = nil,
        currentItemStrokeStyle: String? = nil,
        currentItemRoughness: Double? = nil,
        currentItemOpacity: Double? = nil,
        currentItemFontFamily: Int? = nil,
        currentItemFontSize: Double? = nil,
        extraFields: [String: JSONValue] = [:]
    ) {
        self.viewBackgroundColor = viewBackgroundColor
        self.gridSize = gridSize
        self.gridStep = gridStep
        self.gridModeEnabled = gridModeEnabled
        self.scrollX = scrollX
        self.scrollY = scrollY
        self.zoom = zoom
        self.theme = theme
        self.currentItemStrokeColor = currentItemStrokeColor
        self.currentItemBackgroundColor = currentItemBackgroundColor
        self.currentItemFillStyle = currentItemFillStyle
        self.currentItemStrokeWidth = currentItemStrokeWidth
        self.currentItemStrokeStyle = currentItemStrokeStyle
        self.currentItemRoughness = currentItemRoughness
        self.currentItemOpacity = currentItemOpacity
        self.currentItemFontFamily = currentItemFontFamily
        self.currentItemFontSize = currentItemFontSize
        self.extraFields = extraFields
    }

    private static let knownKeys: Set<String> = [
        "viewBackgroundColor", "gridSize", "gridStep", "gridModeEnabled",
        "scrollX", "scrollY", "zoom", "theme",
        "currentItemStrokeColor", "currentItemBackgroundColor",
        "currentItemFillStyle", "currentItemStrokeWidth",
        "currentItemStrokeStyle", "currentItemRoughness",
        "currentItemOpacity", "currentItemFontFamily", "currentItemFontSize"
    ]

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: DynamicCodingKey.self)
        self.viewBackgroundColor = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("viewBackgroundColor")) ?? "#ffffff"
        self.gridSize = try c.decodeIfPresent(Int.self, forKey: DynamicCodingKey("gridSize"))
        self.gridStep = try c.decodeIfPresent(Int.self, forKey: DynamicCodingKey("gridStep"))
        self.gridModeEnabled = try c.decodeIfPresent(Bool.self, forKey: DynamicCodingKey("gridModeEnabled"))
        self.scrollX = try c.decodeIfPresent(Double.self, forKey: DynamicCodingKey("scrollX"))
        self.scrollY = try c.decodeIfPresent(Double.self, forKey: DynamicCodingKey("scrollY"))
        self.zoom = try c.decodeIfPresent(AppStateZoom.self, forKey: DynamicCodingKey("zoom"))
        self.theme = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("theme"))
        self.currentItemStrokeColor = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("currentItemStrokeColor"))
        self.currentItemBackgroundColor = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("currentItemBackgroundColor"))
        self.currentItemFillStyle = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("currentItemFillStyle"))
        self.currentItemStrokeWidth = try c.decodeIfPresent(Double.self, forKey: DynamicCodingKey("currentItemStrokeWidth"))
        self.currentItemStrokeStyle = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("currentItemStrokeStyle"))
        self.currentItemRoughness = try c.decodeIfPresent(Double.self, forKey: DynamicCodingKey("currentItemRoughness"))
        self.currentItemOpacity = try c.decodeIfPresent(Double.self, forKey: DynamicCodingKey("currentItemOpacity"))
        self.currentItemFontFamily = try c.decodeIfPresent(Int.self, forKey: DynamicCodingKey("currentItemFontFamily"))
        self.currentItemFontSize = try c.decodeIfPresent(Double.self, forKey: DynamicCodingKey("currentItemFontSize"))

        var extras: [String: JSONValue] = [:]
        for key in c.allKeys where !Self.knownKeys.contains(key.stringValue) {
            if let value = try? c.decode(JSONValue.self, forKey: key) {
                extras[key.stringValue] = value
            }
        }
        self.extraFields = extras
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: DynamicCodingKey.self)
        try c.encode(viewBackgroundColor, forKey: DynamicCodingKey("viewBackgroundColor"))
        try c.encodeIfPresent(gridSize, forKey: DynamicCodingKey("gridSize"))
        try c.encodeIfPresent(gridStep, forKey: DynamicCodingKey("gridStep"))
        try c.encodeIfPresent(gridModeEnabled, forKey: DynamicCodingKey("gridModeEnabled"))
        try c.encodeIfPresent(scrollX, forKey: DynamicCodingKey("scrollX"))
        try c.encodeIfPresent(scrollY, forKey: DynamicCodingKey("scrollY"))
        try c.encodeIfPresent(zoom, forKey: DynamicCodingKey("zoom"))
        try c.encodeIfPresent(theme, forKey: DynamicCodingKey("theme"))
        try c.encodeIfPresent(currentItemStrokeColor, forKey: DynamicCodingKey("currentItemStrokeColor"))
        try c.encodeIfPresent(currentItemBackgroundColor, forKey: DynamicCodingKey("currentItemBackgroundColor"))
        try c.encodeIfPresent(currentItemFillStyle, forKey: DynamicCodingKey("currentItemFillStyle"))
        try c.encodeIfPresent(currentItemStrokeWidth, forKey: DynamicCodingKey("currentItemStrokeWidth"))
        try c.encodeIfPresent(currentItemStrokeStyle, forKey: DynamicCodingKey("currentItemStrokeStyle"))
        try c.encodeIfPresent(currentItemRoughness, forKey: DynamicCodingKey("currentItemRoughness"))
        try c.encodeIfPresent(currentItemOpacity, forKey: DynamicCodingKey("currentItemOpacity"))
        try c.encodeIfPresent(currentItemFontFamily, forKey: DynamicCodingKey("currentItemFontFamily"))
        try c.encodeIfPresent(currentItemFontSize, forKey: DynamicCodingKey("currentItemFontSize"))

        for (k, v) in extraFields where !Self.knownKeys.contains(k) {
            try c.encode(v, forKey: DynamicCodingKey(k))
        }
    }
}

// MARK: - ExcalidrawBinaryFile

public struct ExcalidrawBinaryFile: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var mimeType: String
    public var dataURL: String
    public var created: Int64?
    public var lastRetrieved: Int64?
    public var extraFields: [String: JSONValue]

    public init(
        id: String,
        mimeType: String,
        dataURL: String,
        created: Int64? = nil,
        lastRetrieved: Int64? = nil,
        extraFields: [String: JSONValue] = [:]
    ) {
        self.id = id
        self.mimeType = mimeType
        self.dataURL = dataURL
        self.created = created
        self.lastRetrieved = lastRetrieved
        self.extraFields = extraFields
    }

    private static let knownKeys: Set<String> = [
        "id", "mimeType", "dataURL", "created", "lastRetrieved"
    ]

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: DynamicCodingKey.self)
        self.id = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("id")) ?? ""
        self.mimeType = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("mimeType")) ?? "application/octet-stream"
        self.dataURL = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("dataURL")) ?? ""
        self.created = try c.decodeIfPresent(Int64.self, forKey: DynamicCodingKey("created"))
        self.lastRetrieved = try c.decodeIfPresent(Int64.self, forKey: DynamicCodingKey("lastRetrieved"))

        var extras: [String: JSONValue] = [:]
        for key in c.allKeys where !Self.knownKeys.contains(key.stringValue) {
            if let value = try? c.decode(JSONValue.self, forKey: key) {
                extras[key.stringValue] = value
            }
        }
        self.extraFields = extras
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: DynamicCodingKey.self)
        try c.encode(id, forKey: DynamicCodingKey("id"))
        try c.encode(mimeType, forKey: DynamicCodingKey("mimeType"))
        try c.encode(dataURL, forKey: DynamicCodingKey("dataURL"))
        try c.encodeIfPresent(created, forKey: DynamicCodingKey("created"))
        try c.encodeIfPresent(lastRetrieved, forKey: DynamicCodingKey("lastRetrieved"))
        for (k, v) in extraFields where !Self.knownKeys.contains(k) {
            try c.encode(v, forKey: DynamicCodingKey(k))
        }
    }
}

// MARK: - ExcalidrawDocument

public struct ExcalidrawDocument: Codable, Equatable, Hashable, Sendable {
    public var type: String
    public var version: Int
    public var source: String
    public var elements: [ExcalidrawElement]
    public var appState: ExcalidrawAppState
    public var files: [String: ExcalidrawBinaryFile]
    public var extraFields: [String: JSONValue]

    public init(
        type: String = "excalidraw",
        version: Int = 2,
        source: String = "excalidraw-studio-ios",
        elements: [ExcalidrawElement] = [],
        appState: ExcalidrawAppState = ExcalidrawAppState(),
        files: [String: ExcalidrawBinaryFile] = [:],
        extraFields: [String: JSONValue] = [:]
    ) {
        self.type = type
        self.version = version
        self.source = source
        self.elements = elements
        self.appState = appState
        self.files = files
        self.extraFields = extraFields
    }

    public static func empty(source: String = "excalidraw-studio-ios") -> ExcalidrawDocument {
        ExcalidrawDocument(source: source)
    }

    public var activeElements: [ExcalidrawElement] {
        elements.filter { !$0.isDeleted }
    }

    public func element(withID id: String) -> ExcalidrawElement? {
        elements.first { $0.id == id }
    }

    private static let knownKeys: Set<String> = [
        "type", "version", "source", "elements", "appState", "files"
    ]

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: DynamicCodingKey.self)
        self.type = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("type")) ?? "excalidraw"
        self.version = try c.decodeIfPresent(Int.self, forKey: DynamicCodingKey("version")) ?? 2
        self.source = try c.decodeIfPresent(String.self, forKey: DynamicCodingKey("source")) ?? "excalidraw-studio-ios"
        self.elements = try c.decodeIfPresent([ExcalidrawElement].self, forKey: DynamicCodingKey("elements")) ?? []
        self.appState = try c.decodeIfPresent(ExcalidrawAppState.self, forKey: DynamicCodingKey("appState")) ?? ExcalidrawAppState()
        self.files = try c.decodeIfPresent([String: ExcalidrawBinaryFile].self, forKey: DynamicCodingKey("files")) ?? [:]

        var extras: [String: JSONValue] = [:]
        for key in c.allKeys where !Self.knownKeys.contains(key.stringValue) {
            if let value = try? c.decode(JSONValue.self, forKey: key) {
                extras[key.stringValue] = value
            }
        }
        self.extraFields = extras
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: DynamicCodingKey.self)
        try c.encode(type, forKey: DynamicCodingKey("type"))
        try c.encode(version, forKey: DynamicCodingKey("version"))
        try c.encode(source, forKey: DynamicCodingKey("source"))
        try c.encode(elements, forKey: DynamicCodingKey("elements"))
        try c.encode(appState, forKey: DynamicCodingKey("appState"))
        try c.encode(files, forKey: DynamicCodingKey("files"))
        for (k, v) in extraFields where !Self.knownKeys.contains(k) {
            try c.encode(v, forKey: DynamicCodingKey(k))
        }
    }
}

// MARK: - Studio Workspace / Rust Server Schema Models

public struct SceneMeta: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var slug: String
    public var name: String
    public var updatedAt: UInt64

    public var id: String { slug }

    public init(slug: String, name: String, updatedAt: UInt64 = UInt64(Date().timeIntervalSince1970)) {
        self.slug = slug
        self.name = name
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case slug
        case name
        case updatedAt = "updated_at"
    }
}

public struct ProjectSummary: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var slug: String
    public var name: String
    public var createdAt: UInt64
    public var updatedAt: UInt64
    public var scenes: [SceneMeta]

    public var id: String { slug }

    public init(
        slug: String,
        name: String,
        createdAt: UInt64 = UInt64(Date().timeIntervalSince1970),
        updatedAt: UInt64 = UInt64(Date().timeIntervalSince1970),
        scenes: [SceneMeta] = []
    ) {
        self.slug = slug
        self.name = name
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.scenes = scenes
    }

    enum CodingKeys: String, CodingKey {
        case slug
        case name
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case scenes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.slug = try c.decode(String.self, forKey: .slug)
        self.name = try c.decode(String.self, forKey: .name)
        self.createdAt = try c.decodeIfPresent(UInt64.self, forKey: .createdAt) ?? 0
        self.updatedAt = try c.decodeIfPresent(UInt64.self, forKey: .updatedAt) ?? 0
        self.scenes = try c.decodeIfPresent([SceneMeta].self, forKey: .scenes) ?? []
    }
}

public struct SceneCodeDocument: Codable, Equatable, Hashable, Sendable {
    public var mermaid: String?
    public var plantuml: String?
    public var mmdPath: String
    public var pumlPath: String
    public var externalChange: String?

    public init(
        mermaid: String? = nil,
        plantuml: String? = nil,
        mmdPath: String = "",
        pumlPath: String = "",
        externalChange: String? = nil
    ) {
        self.mermaid = mermaid
        self.plantuml = plantuml
        self.mmdPath = mmdPath
        self.pumlPath = pumlPath
        self.externalChange = externalChange
    }

    enum CodingKeys: String, CodingKey {
        case mermaid
        case plantuml
        case mmdPath = "mmd_path"
        case pumlPath = "puml_path"
        case externalChange = "external_change"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.mermaid = try c.decodeIfPresent(String.self, forKey: .mermaid)
        self.plantuml = try c.decodeIfPresent(String.self, forKey: .plantuml)
        self.mmdPath = try c.decodeIfPresent(String.self, forKey: .mmdPath) ?? ""
        self.pumlPath = try c.decodeIfPresent(String.self, forKey: .pumlPath) ?? ""
        self.externalChange = try c.decodeIfPresent(String.self, forKey: .externalChange)
    }
}

public struct StudioLiveEvent: Codable, Equatable, Hashable, Sendable {
    public var eventId: String
    public var kind: String
    public var project: String?
    public var scene: String?
    public var source: String
    public var clientId: String?
    public var updatedAt: UInt64

    public init(
        eventId: String,
        kind: String,
        project: String? = nil,
        scene: String? = nil,
        source: String,
        clientId: String? = nil,
        updatedAt: UInt64
    ) {
        self.eventId = eventId
        self.kind = kind
        self.project = project
        self.scene = scene
        self.source = source
        self.clientId = clientId
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case eventId = "event_id"
        case kind
        case project
        case scene
        case source
        case clientId = "client_id"
        case updatedAt = "updated_at"
    }
}

public struct StorageConfigStatus: Codable, Equatable, Hashable, Sendable {
    public var dataDir: String
    public var defaultDataDir: String
    public var isCustomDataDir: Bool

    public init(dataDir: String, defaultDataDir: String, isCustomDataDir: Bool) {
        self.dataDir = dataDir
        self.defaultDataDir = defaultDataDir
        self.isCustomDataDir = isCustomDataDir
    }

    enum CodingKeys: String, CodingKey {
        case dataDir = "data_dir"
        case defaultDataDir = "default_data_dir"
        case isCustomDataDir = "is_custom_data_dir"
    }
}
