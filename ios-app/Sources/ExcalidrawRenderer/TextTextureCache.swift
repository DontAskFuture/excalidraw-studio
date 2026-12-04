import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Metal
import simd

/// Describes a rasterized text label cached as an `MTLTexture`.
public struct CachedTextTexture {
    public let texture: MTLTexture
    /// Logical size of the rendered text box in scene units (points at zoom = 1).
    public let logicalSize: CGSize
    /// Backing pixel scale used to rasterize this texture.
    public let rasterScale: CGFloat
}

/// Cache key identifying a rendered multi-line Excalidraw text label (color-independent `.r8Unorm` mask).
public struct TextRenderKey: Hashable, Sendable {
    public let text: String
    public let fontFamily: Int
    public let fontSizeTenths: Int
    public let textAlign: String
    public let maxWidthRounded: Int
    public let scaleBucket: Int

    public init(
        text: String,
        fontFamily: Int,
        fontSize: Double,
        colorHex: String = "",
        textAlign: String,
        maxWidth: Double?,
        rasterScale: CGFloat
    ) {
        _ = colorHex // Color is applied dynamically in `texturedFragment` so recoloring is a 100% cache hit.
        self.text = text
        self.fontFamily = fontFamily
        self.fontSizeTenths = Int((fontSize * 10.0).rounded())
        self.textAlign = textAlign.lowercased()
        if let maxWidth, maxWidth.isFinite, maxWidth > 0 {
            self.maxWidthRounded = Int(maxWidth.rounded())
        } else {
            self.maxWidthRounded = 0
        }
        let clampedScale = min(max(rasterScale, 1.0), 4.0)
        self.scaleBucket = Int((clampedScale * 2.0).rounded())
    }
}

/// Shared CoreText font & attributed-string builder used by both `TextTextureCache` (Metal)
/// and `CanvasSnapshotRenderer` (CoreGraphics PNG export) so text metrics match 1:1.
public enum ExcalidrawTypography {
    private struct FontCacheKey: Hashable {
        let family: Int
        let sizeTenths: Int
    }

    private final class FontCacheBox: @unchecked Sendable {
        let lock = NSLock()
        var entries: [FontCacheKey: CTFont] = [:]
    }

    private static let fontCache = FontCacheBox()

    /// Resolves an Excalidraw `fontFamily` integer into a cached cross-platform `CTFont`.
    /// - 1: Virgil / hand-drawn
    /// - 2: Helvetica / sans-serif
    /// - 3: Cascadia / monospace
    /// - 4/5: Excalifont / Nunito / Comic Shanns
    public static func ctFont(family: Int, size: CGFloat) -> CTFont {
        let clampedSize = max(size, 4.0)
        let key = FontCacheKey(family: family, sizeTenths: Int((clampedSize * 10.0).rounded()))
        fontCache.lock.lock()
        if let cached = fontCache.entries[key] {
            fontCache.lock.unlock()
            return cached
        }
        fontCache.lock.unlock()

        let resolved = resolveCTFontUncached(family: family, clampedSize: clampedSize)

        fontCache.lock.lock()
        if fontCache.entries.count > 256 {
            fontCache.entries.removeAll(keepingCapacity: true)
        }
        fontCache.entries[key] = resolved
        fontCache.lock.unlock()
        return resolved
    }

    private static func resolveCTFontUncached(family: Int, clampedSize: CGFloat) -> CTFont {
        let candidateNames: [String]
        switch family {
        case 1, 5:
            // Hand-drawn / Excalifont feel with clean Apple fallbacks on both iOS & macOS.
            candidateNames = ["Virgil", "Excalifont", "ChalkboardSE-Regular", "Noteworthy-Light", "MarkerFelt-Thin"]
        case 3:
            candidateNames = ["CascadiaCode-Regular", "SFMono-Regular", "Menlo-Regular", "Courier"]
        case 4:
            candidateNames = ["ComicShanns-Regular", "ChalkboardSE-Regular", "HelveticaNeue"]
        default:
            // Excalidraw family 2 (Helvetica / clean sans) or unknown
            candidateNames = ["HelveticaNeue", "Helvetica", "ArialMT"]
        }

        for name in candidateNames {
            let font = CTFontCreateWithName(name as CFString, clampedSize, nil)
            let resolvedName = CTFontCopyPostScriptName(font) as String
            if resolvedName.caseInsensitiveCompare(name) == .orderedSame
                || resolvedName.lowercased().contains(name.lowercased().prefix(6)) {
                return font
            }
        }

        if family == 3 {
            return CTFontCreateUIFontForLanguage(.userFixedPitch, clampedSize, nil)
                ?? CTFontCreateWithName("Menlo-Regular" as CFString, clampedSize, nil)
        }
        return CTFontCreateUIFontForLanguage(.system, clampedSize, nil)
            ?? CTFontCreateWithName("HelveticaNeue" as CFString, clampedSize, nil)
    }

    /// Maps an Excalidraw `fontFamily` integer to a clean CSS `font-family` list for SVG export.
    public static func svgFontFamily(family: Int) -> String {
        switch family {
        case 1, 5:
            return "'Virgil', 'Chalkboard SE', 'Marker Felt', 'Comic Sans MS', cursive, sans-serif"
        case 3:
            return "'Cascadia Code', 'SF Mono', 'Menlo', monospace"
        default:
            return "'Helvetica Neue', -apple-system, BlinkMacSystemFont, 'Segoe UI', sans-serif"
        }
    }

    /// Builds a CoreText-ready `NSAttributedString` with alignment and Excalidraw line-height (1.25x).
    public static func attributedString(
        text: String,
        fontFamily: Int,
        fontSize: CGFloat,
        color: CGColor,
        textAlign: String,
        lineHeightMultiplier: CGFloat = 1.25
    ) -> NSAttributedString {
        let font = ctFont(family: fontFamily, size: fontSize)
        let alignment: CTTextAlignment
        switch textAlign.lowercased() {
        case "center":
            alignment = .center
        case "right":
            alignment = .right
        default:
            alignment = .left
        }

        let lineHeight = fontSize * lineHeightMultiplier
        let lineBreakMode: CTLineBreakMode = .byWordWrapping

        let paragraphStyle: CTParagraphStyle = withUnsafePointer(to: alignment) { alignPtr in
            withUnsafePointer(to: lineHeight) { lhPtr in
                withUnsafePointer(to: lineBreakMode) { lbPtr in
                    let settings = [
                        CTParagraphStyleSetting(
                            spec: .alignment,
                            valueSize: MemoryLayout<CTTextAlignment>.size,
                            value: alignPtr
                        ),
                        CTParagraphStyleSetting(
                            spec: .minimumLineHeight,
                            valueSize: MemoryLayout<CGFloat>.size,
                            value: lhPtr
                        ),
                        CTParagraphStyleSetting(
                            spec: .maximumLineHeight,
                            valueSize: MemoryLayout<CGFloat>.size,
                            value: lhPtr
                        ),
                        CTParagraphStyleSetting(
                            spec: .lineBreakMode,
                            valueSize: MemoryLayout<CTLineBreakMode>.size,
                            value: lbPtr
                        ),
                    ]
                    return CTParagraphStyleCreate(settings, settings.count)
                }
            }
        }

        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraphStyle,
        ]
        return NSAttributedString(string: text, attributes: attrs)
    }

    /// Measures multi-line text using `CTFramesetter`, returning the exact bounding box in scene units.
    public static func measure(
        attributedString: NSAttributedString,
        maxWidth: CGFloat?
    ) -> CGSize {
        let framesetter = CTFramesetterCreateWithAttributedString(attributedString)
        let constraint = CGSize(
            width: (maxWidth ?? 0) > 1 ? maxWidth! : CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRange(location: 0, length: attributedString.length),
            nil,
            constraint,
            nil
        )
        return CGSize(
            width: ceil(max(suggested.width, 1)),
            height: ceil(max(suggested.height, 1))
        )
    }

    /// Renders `attributedString` into a premultiplied RGBA8 `CGContext` with top-left origin semantics.
    public static func drawAttributedText(
        _ attributedString: NSAttributedString,
        in context: CGContext,
        rect: CGRect
    ) {
        guard rect.width > 0.5, rect.height > 0.5 else { return }
        let framesetter = CTFramesetterCreateWithAttributedString(attributedString)

        context.saveGState()
        // CoreText expects an unflipped Y-up coordinate system inside the text rect.
        context.translateBy(x: rect.minX, y: rect.minY + rect.height)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity

        let path = CGPath(rect: CGRect(origin: .zero, size: rect.size), transform: nil)
        let frame = CTFramesetterCreateFrame(
            framesetter,
            CFRange(location: 0, length: attributedString.length),
            path,
            nil
        )
        CTFrameDraw(frame, context)
        context.restoreGState()
    }
}

/// Byte-budgeted LRU Metal texture cache for single-channel `.r8Unorm` CoreText glyph masks
/// (75% smaller than RGBA8, color-independent) and embedded Excalidraw images.
public final class TextTextureCache {
    private struct TextEntry {
        let value: CachedTextTexture
        let byteSize: Int
        var lastUsedTick: UInt64
    }

    private struct ImageEntry {
        let texture: MTLTexture
        let byteSize: Int
        var lastUsedTick: UInt64
    }

    private let device: MTLDevice
    private let maxTextEntries: Int
    private let maxImageEntries: Int
    public let maxTextBytes: Int
    public let maxImageBytes: Int
    public private(set) var currentTextBytes: Int = 0
    public private(set) var currentImageBytes: Int = 0

    private var tick: UInt64 = 0
    private var textEntries: [TextRenderKey: TextEntry] = [:]
    private var imageEntries: [String: ImageEntry] = [:]

    public init(
        device: MTLDevice,
        maxTextEntries: Int = 512,
        maxImageEntries: Int = 64,
        maxTextBytes: Int = 24 * 1024 * 1024,
        maxImageBytes: Int = 128 * 1024 * 1024
    ) {
        self.device = device
        self.maxTextEntries = max(maxTextEntries, 8)
        self.maxImageEntries = max(maxImageEntries, 4)
        self.maxTextBytes = max(maxTextBytes, 64 * 1024)
        self.maxImageBytes = max(maxImageBytes, 256 * 1024)
    }

    public var cachedTextCount: Int { textEntries.count }
    public var cachedImageCount: Int { imageEntries.count }

    /// Clears all cached glyph and image textures, releasing GPU memory immediately.
    public func removeAll() {
        textEntries.removeAll()
        imageEntries.removeAll()
        currentTextBytes = 0
        currentImageBytes = 0
    }

    /// Returns a cached (or freshly rasterized) single-channel `.r8Unorm` `MTLTexture` mask for an Excalidraw text label.
    public func textureForText(
        _ text: String,
        fontFamily: Int,
        fontSize: Double,
        colorHex: String = "",
        textAlign: String,
        maxWidth: Double?,
        rasterScale: CGFloat
    ) -> CachedTextTexture? {
        guard !text.isEmpty else { return nil }
        let clampedScale = min(max(rasterScale, 1.0), 4.0)
        // Quantize scale to 0.5x buckets to prevent thrashing textures during smooth pinch-zoom.
        let quantizedScale = (clampedScale * 2.0).rounded() / 2.0

        let key = TextRenderKey(
            text: text,
            fontFamily: fontFamily,
            fontSize: fontSize,
            colorHex: colorHex,
            textAlign: textAlign,
            maxWidth: maxWidth,
            rasterScale: quantizedScale
        )

        tick &+= 1
        if var existing = textEntries[key] {
            existing.lastUsedTick = tick
            textEntries[key] = existing
            return existing.value
        }

        // Rasterize white (1.0) glyphs onto a 1-byte-per-pixel grayscale mask; vertex color tints in shader.
        let graySpace = CGColorSpaceCreateDeviceGray()
        let whiteColor = CGColor(colorSpace: graySpace, components: [1.0, 1.0])
            ?? ColorParser.cgColor(from: SIMD4<Float>(1, 1, 1, 1))
        let attr = ExcalidrawTypography.attributedString(
            text: text,
            fontFamily: fontFamily,
            fontSize: CGFloat(max(fontSize, 4.0)),
            color: whiteColor,
            textAlign: textAlign
        )

        let measured = ExcalidrawTypography.measure(
            attributedString: attr,
            maxWidth: maxWidth.map { CGFloat($0) }
        )

        // Add subtle padding around glyph descenders/overhangs (italic/hand-drawn fonts).
        let pad: CGFloat = 4.0
        let logicalWidth = max(maxWidth.map { CGFloat($0) } ?? measured.width, measured.width) + pad * 2.0
        let logicalHeight = measured.height + pad * 2.0

        // Guard against extreme GPU texture dimensions.
        let maxDim: CGFloat = 4096.0
        let safeScale = min(quantizedScale, min(maxDim / max(logicalWidth, 1), maxDim / max(logicalHeight, 1)))
        let pixelWidth = max(1, Int(ceil(logicalWidth * safeScale)))
        let pixelHeight = max(1, Int(ceil(logicalHeight * safeScale)))

        let bytesPerRow = pixelWidth // 1 byte per pixel (.r8Unorm) -> 75% less RAM & bandwidth than RGBA8!
        let byteSize = bytesPerRow * pixelHeight
        var pixelBuffer = [UInt8](repeating: 0, count: byteSize)

        let drawn: Bool = pixelBuffer.withUnsafeMutableBytes { rawBuf in
            guard let baseAddress = rawBuf.baseAddress else { return false }
            guard let ctx = CGContext(
                data: baseAddress,
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: graySpace,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else {
                return false
            }

            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.setAllowsFontSmoothing(false)
            ctx.setShouldSmoothFonts(false)
            ctx.setAllowsFontSubpixelPositioning(true)
            ctx.setShouldSubpixelPositionFonts(true)

            // Flip CGContext so y=0 is top (matching Metal texture coordinates v=0 at top).
            ctx.translateBy(x: 0, y: CGFloat(pixelHeight))
            ctx.scaleBy(x: safeScale, y: -safeScale)

            let drawRect = CGRect(
                x: pad,
                y: pad,
                width: logicalWidth - pad * 2.0,
                height: logicalHeight - pad * 2.0
            )
            ExcalidrawTypography.drawAttributedText(attr, in: ctx, rect: drawRect)
            return true
        }

        guard drawn else { return nil }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: pixelWidth,
            height: pixelHeight,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        guard let texture = device.makeTexture(descriptor: desc) else { return nil }

        pixelBuffer.withUnsafeBytes { rawBuf in
            guard let baseAddress = rawBuf.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake2D(0, 0, pixelWidth, pixelHeight),
                mipmapLevel: 0,
                withBytes: baseAddress,
                bytesPerRow: bytesPerRow
            )
        }

        let result = CachedTextTexture(
            texture: texture,
            logicalSize: CGSize(width: logicalWidth, height: logicalHeight),
            rasterScale: safeScale
        )

        evictTextIfNeeded(incomingBytes: byteSize)
        textEntries[key] = TextEntry(value: result, byteSize: byteSize, lastUsedTick: tick)
        currentTextBytes += byteSize
        return result
    }

    /// Decodes and caches an embedded Excalidraw image (from a `data:image/...;base64,...` data URL) as an `MTLTexture`.
    public func textureForImage(fileID: String, dataURL: String) -> MTLTexture? {
        tick &+= 1
        if var existing = imageEntries[fileID] {
            existing.lastUsedTick = tick
            imageEntries[fileID] = existing
            return existing.texture
        }

        guard let imageData = Self.decodeDataURL(dataURL),
              let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }

        let maxDim = 2048
        let srcW = cgImage.width
        let srcH = cgImage.height
        guard srcW > 0, srcH > 0 else { return nil }

        let scale = min(1.0, min(Double(maxDim) / Double(srcW), Double(maxDim) / Double(srcH)))
        let width = max(1, Int((Double(srcW) * scale).rounded()))
        let height = max(1, Int((Double(srcH) * scale).rounded()))
        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * height)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        let rendered: Bool = buffer.withUnsafeMutableBytes { rawBuf in
            guard let baseAddress = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: baseAddress,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }

        guard rendered else { return nil }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        guard let texture = device.makeTexture(descriptor: desc) else { return nil }

        buffer.withUnsafeBytes { rawBuf in
            guard let baseAddress = rawBuf.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: baseAddress,
                bytesPerRow: bytesPerRow
            )
        }

        let imageByteSize = bytesPerRow * height
        evictImageIfNeeded(incomingBytes: imageByteSize)
        imageEntries[fileID] = ImageEntry(texture: texture, byteSize: imageByteSize, lastUsedTick: tick)
        currentImageBytes += imageByteSize
        return texture
    }

    /// Extracts raw image bytes from a base64 `data:` URI.
    public static func decodeDataURL(_ dataURL: String) -> Data? {
        guard let commaIndex = dataURL.firstIndex(of: ",") else {
            return Data(base64Encoded: dataURL, options: .ignoreUnknownCharacters)
        }
        let header = dataURL[..<commaIndex].lowercased()
        let payload = String(dataURL[dataURL.index(after: commaIndex)...])
        if header.contains(";base64") {
            return Data(base64Encoded: payload, options: .ignoreUnknownCharacters)
        }
        return payload.removingPercentEncoding?.data(using: .utf8)
    }

    private func evictTextIfNeeded(incomingBytes: Int) {
        while !textEntries.isEmpty &&
                (textEntries.count >= maxTextEntries || (currentTextBytes + incomingBytes) > maxTextBytes) {
            guard let oldestKey = textEntries.min(by: { $0.value.lastUsedTick < $1.value.lastUsedTick })?.key,
                  let removed = textEntries.removeValue(forKey: oldestKey) else {
                break
            }
            currentTextBytes = max(0, currentTextBytes - removed.byteSize)
        }
    }

    private func evictImageIfNeeded(incomingBytes: Int) {
        while !imageEntries.isEmpty &&
                (imageEntries.count >= maxImageEntries || (currentImageBytes + incomingBytes) > maxImageBytes) {
            guard let oldestKey = imageEntries.min(by: { $0.value.lastUsedTick < $1.value.lastUsedTick })?.key,
                  let removed = imageEntries.removeValue(forKey: oldestKey) else {
                break
            }
            currentImageBytes = max(0, currentImageBytes - removed.byteSize)
        }
    }
}
