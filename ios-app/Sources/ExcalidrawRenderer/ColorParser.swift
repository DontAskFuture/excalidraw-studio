import CoreGraphics
import Foundation
import simd

/// Parses Excalidraw/CSS color strings (`#rgb`, `#rgba`, `#rrggbb`, `#rrggbbaa`,
/// `rgb(...)`, `rgba(...)`, `"transparent"`, `"none"`, and common CSS names) into
/// linear-friendly RGBA `SIMD4<Float>` and `CGColor` values.
public enum ColorParser {
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    /// Parses a color string into straight RGBA channels in `[0, 1]`.
    /// Returns `nil` for `"transparent"`, `"none"`, or unparseable strings.
    public static func parseRGBA(_ raw: String?) -> SIMD4<Float>? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || trimmed == "transparent" || trimmed == "none" {
            return nil
        }

        if trimmed.hasPrefix("#") {
            return parseHex(String(trimmed.dropFirst()))
        }

        if trimmed.hasPrefix("rgba(") && trimmed.hasSuffix(")") {
            return parseRGBFunction(String(trimmed.dropFirst(5).dropLast()), expectAlpha: true)
        }

        if trimmed.hasPrefix("rgb(") && trimmed.hasSuffix(")") {
            return parseRGBFunction(String(trimmed.dropFirst(4).dropLast()), expectAlpha: false)
        }

        return namedColor(trimmed)
    }

    /// Parses a color string and applies Excalidraw element opacity (`0...100`), returning
    /// `fallback` if the color cannot be parsed (or `nil` when `isTransparent` is true).
    public static func parseRGBA(
        _ raw: String?,
        opacityPercent: Double,
        fallback: SIMD4<Float> = SIMD4<Float>(0.118, 0.118, 0.118, 1.0)
    ) -> SIMD4<Float> {
        let base = parseRGBA(raw) ?? fallback
        let opacityScale = Float(min(max(opacityPercent / 100.0, 0.0), 1.0))
        return SIMD4<Float>(base.x, base.y, base.z, base.w * opacityScale)
    }

    /// Returns `true` when the raw color represents a transparent / empty fill.
    public static func isTransparent(_ raw: String?) -> Bool {
        guard let raw else { return true }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || trimmed == "transparent" || trimmed == "none" {
            return true
        }
        if let rgba = parseRGBA(trimmed) {
            return rgba.w <= 0.0001
        }
        return false
    }

    /// Converts straight RGBA `SIMD4<Float>` into an sRGB `CGColor`.
    public static func cgColor(from rgba: SIMD4<Float>) -> CGColor {
        let components: [CGFloat] = [
            CGFloat(min(max(rgba.x, 0), 1)),
            CGFloat(min(max(rgba.y, 0), 1)),
            CGFloat(min(max(rgba.z, 0), 1)),
            CGFloat(min(max(rgba.w, 0), 1)),
        ]
        return CGColor(colorSpace: sRGBColorSpace, components: components)
            ?? CGColor(red: components[0], green: components[1], blue: components[2], alpha: components[3])
    }

    /// Parses a CSS/Excalidraw color string directly into an sRGB `CGColor` with element opacity (`0...100`).
    public static func cgColor(_ raw: String?, opacityPercent: Double = 100.0) -> CGColor? {
        guard let base = parseRGBA(raw) else { return nil }
        let opacityScale = Float(min(max(opacityPercent / 100.0, 0.0), 1.0))
        let scaled = SIMD4<Float>(base.x, base.y, base.z, base.w * opacityScale)
        if scaled.w <= 0.0001 {
            return nil
        }
        return cgColor(from: scaled)
    }

    private static func parseHex(_ hex: String) -> SIMD4<Float>? {
        let chars = Array(hex)
        switch chars.count {
        case 3:
            guard let r = hexNibble(chars[0]),
                  let g = hexNibble(chars[1]),
                  let b = hexNibble(chars[2]) else { return nil }
            return SIMD4<Float>(Float(r * 17) / 255.0, Float(g * 17) / 255.0, Float(b * 17) / 255.0, 1.0)
        case 4:
            guard let r = hexNibble(chars[0]),
                  let g = hexNibble(chars[1]),
                  let b = hexNibble(chars[2]),
                  let a = hexNibble(chars[3]) else { return nil }
            return SIMD4<Float>(Float(r * 17) / 255.0, Float(g * 17) / 255.0, Float(b * 17) / 255.0, Float(a * 17) / 255.0)
        case 6:
            guard let value = UInt32(hex, radix: 16) else { return nil }
            let r = Float((value >> 16) & 0xFF) / 255.0
            let g = Float((value >> 8) & 0xFF) / 255.0
            let b = Float(value & 0xFF) / 255.0
            return SIMD4<Float>(r, g, b, 1.0)
        case 8:
            guard let value = UInt32(hex, radix: 16) else { return nil }
            let r = Float((value >> 24) & 0xFF) / 255.0
            let g = Float((value >> 16) & 0xFF) / 255.0
            let b = Float((value >> 8) & 0xFF) / 255.0
            let a = Float(value & 0xFF) / 255.0
            return SIMD4<Float>(r, g, b, a)
        default:
            return nil
        }
    }

    private static func hexNibble(_ ch: Character) -> UInt32? {
        UInt32(String(ch), radix: 16)
    }

    private static func parseRGBFunction(_ body: String, expectAlpha: Bool) -> SIMD4<Float>? {
        let parts = body
            .split(whereSeparator: { $0 == "," || $0 == "/" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        if expectAlpha {
            guard parts.count == 4,
                  let r = parseChannel(parts[0]),
                  let g = parseChannel(parts[1]),
                  let b = parseChannel(parts[2]),
                  let a = parseAlpha(parts[3]) else { return nil }
            return SIMD4<Float>(r, g, b, a)
        } else {
            guard parts.count == 3 || parts.count == 4,
                  let r = parseChannel(parts[0]),
                  let g = parseChannel(parts[1]),
                  let b = parseChannel(parts[2]) else { return nil }
            let a = parts.count == 4 ? (parseAlpha(parts[3]) ?? 1.0) : 1.0
            return SIMD4<Float>(r, g, b, a)
        }
    }

    private static func parseChannel(_ token: String) -> Float? {
        if token.hasSuffix("%"), let pct = Float(token.dropLast()) {
            return min(max(pct / 100.0, 0), 1)
        }
        guard let val = Float(token) else { return nil }
        return min(max(val / 255.0, 0), 1)
    }

    private static func parseAlpha(_ token: String) -> Float? {
        if token.hasSuffix("%"), let pct = Float(token.dropLast()) {
            return min(max(pct / 100.0, 0), 1)
        }
        guard let val = Float(token) else { return nil }
        return min(max(val, 0), 1)
    }

    private static func namedColor(_ name: String) -> SIMD4<Float>? {
        switch name {
        case "black": return SIMD4<Float>(0, 0, 0, 1)
        case "white": return SIMD4<Float>(1, 1, 1, 1)
        case "red": return SIMD4<Float>(0.878, 0.192, 0.192, 1)
        case "green": return SIMD4<Float>(0.184, 0.620, 0.267, 1)
        case "blue": return SIMD4<Float>(0.098, 0.443, 0.761, 1)
        case "orange": return SIMD4<Float>(0.902, 0.467, 0.0, 1)
        case "yellow": return SIMD4<Float>(0.941, 0.549, 0.0, 1)
        case "purple", "violet": return SIMD4<Float>(0.475, 0.314, 0.949, 1)
        case "teal", "cyan": return SIMD4<Float>(0.047, 0.522, 0.600, 1)
        case "pink": return SIMD4<Float>(0.761, 0.145, 0.361, 1)
        case "gray", "grey": return SIMD4<Float>(0.286, 0.314, 0.341, 1)
        default: return nil
        }
    }
}
