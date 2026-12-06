import Foundation
import simd

/// Vertex layout shared identically between Swift (`ExcalidrawRenderer`) and MSL (`ShaderSources.metalSource`).
///
/// Explicit field ordering guarantees 0 bytes of implicit padding and a 48-byte stride on all Apple platforms.
public struct CanvasVertex: Sendable, Equatable {
    /// Vertex flags governing fragment rasterization behavior.
    public enum Flags: UInt32, Sendable {
        /// Solid filled triangle (no SDF edge feathering).
        case fill = 0
        /// Extruded anti-aliased stroke ribbon (linear edge distance across ribbon width).
        case strokeRibbon = 1
        /// Anti-aliased round cap or round join fan (Euclidean radial distance in `uv`).
        case roundCap = 2
        /// Textured quad (embedded RGBA8 image).
        case texturedQuad = 3
        /// Single-channel `.r8Unorm` CoreText glyph alpha mask tinted by `vertex.color`.
        case alphaMaskQuad = 4
    }

    /// Straight RGBA color in `[0, 1]` (offset 0, 16 bytes).
    public var color: SIMD4<Float>
    /// Vertex position in Excalidraw scene coordinates (offset 16, 8 bytes).
    public var position: SIMD2<Float>
    /// Texture coordinates `[0, 1]` for quads, or unit outward normal / radial vector for strokes (offset 24, 8 bytes).
    public var uv: SIMD2<Float>
    /// Signed normalized distance across stroke width `[-1, 1]`, or `0` for fills/centers (offset 32, 4 bytes).
    public var edgeDistance: Float
    /// True half-width of the stroke in scene units (variable per vertex for Apple Pencil pressure ribbons; offset 36, 4 bytes).
    public var halfWidth: Float
    /// Rendering mode bitmask matching `CanvasVertex.Flags` (offset 40, 4 bytes).
    public var flags: UInt32
    /// Explicit 4-byte tail padding for 16-byte struct alignment (offset 44, 4 bytes).
    public var padding: UInt32

    public init(
        position: SIMD2<Float>,
        color: SIMD4<Float>,
        uv: SIMD2<Float> = .zero,
        edgeDistance: Float = 0,
        halfWidth: Float = 0,
        flags: UInt32 = Flags.fill.rawValue
    ) {
        self.color = color
        self.position = position
        self.uv = uv
        self.edgeDistance = edgeDistance
        self.halfWidth = halfWidth
        self.flags = flags
        self.padding = 0
    }
}

/// Optional canvas background grid overlay mode.
public enum CanvasGridMode: UInt32, Sendable, Equatable, CaseIterable {
    case none = 0
    case dots = 1
    case lines = 2
}

/// Camera and grid uniform buffer shared identically between Swift and MSL.
///
/// Explicit field ordering guarantees 0 bytes of implicit padding and a 64-byte stride.
public struct CameraUniforms: Sendable, Equatable {
    /// Bitmask bit in `gridMode` enabling Excalidraw's GPU dark-mode color transform (`invert(93%) hue-rotate(180deg)`).
    public static let darkModeBit: UInt32 = 1 << 8

    /// Viewport size in points (offset 0, 8 bytes).
    public var viewportSize: SIMD2<Float>
    /// Camera horizontal offset in scene coordinates (offset 8, 4 bytes).
    public var scrollX: Float
    /// Camera vertical offset in scene coordinates (offset 12, 4 bytes).
    public var scrollY: Float
    /// Camera zoom factor (`screenPos = (scenePos + scroll) * zoom`; offset 16, 4 bytes).
    public var zoom: Float
    /// Display backing scale factor (e.g. `2.0` on Retina, `3.0` on iPhone Pro; offset 20, 4 bytes).
    public var pixelScale: Float
    /// Base grid cell spacing in scene units (offset 24, 4 bytes).
    public var gridSpacing: Float
    /// Low byte: `CanvasGridMode.rawValue`; bit 8 (`0x100`): GPU dark-mode color filter flag (offset 28, 4 bytes).
    public var gridMode: UInt32
    /// Subtle grid dot/line color as straight RGBA (offset 32, 16 bytes).
    public var gridColor: SIMD4<Float>
    /// Canvas view background color as straight RGBA (offset 48, 16 bytes).
    public var backgroundColor: SIMD4<Float>

    public init(
        viewportSize: SIMD2<Float>,
        scrollX: Float,
        scrollY: Float,
        zoom: Float,
        pixelScale: Float = 2.0,
        gridSpacing: Float = 20.0,
        gridMode: CanvasGridMode = .none,
        darkMode: Bool = false,
        gridColor: SIMD4<Float> = SIMD4<Float>(0.55, 0.58, 0.62, 0.35),
        backgroundColor: SIMD4<Float> = SIMD4<Float>(1, 1, 1, 1)
    ) {
        self.viewportSize = viewportSize
        self.scrollX = scrollX
        self.scrollY = scrollY
        self.zoom = zoom
        self.pixelScale = pixelScale
        self.gridSpacing = gridSpacing
        self.gridMode = gridMode.rawValue | (darkMode ? Self.darkModeBit : 0)
        self.gridColor = gridColor
        self.backgroundColor = backgroundColor
    }
}

/// Embedded Metal Shading Language (MSL) source compiled at runtime via `MTLDevice.makeLibrary(source:options:)`.
///
/// Embedding MSL avoids relying on `xcrun metal` during SwiftPM CLI builds while remaining 100%
/// compatible with both iOS 17+ (Apple GPU) and macOS 14+ (Apple Silicon / Intel).
public enum ShaderSources {
    public static let metalSource: String = #"""
#include <metal_stdlib>
using namespace metal;

struct CanvasVertex {
    float4 color;
    float2 position;
    float2 uv;
    float edgeDistance;
    float halfWidth;
    uint flags;
    uint padding;
};

struct CameraUniforms {
    float2 viewportSize;
    float scrollX;
    float scrollY;
    float zoom;
    float pixelScale;
    float gridSpacing;
    uint gridMode;
    float4 gridColor;
    float4 backgroundColor;
};

inline float2 sceneToNDC(float2 scenePos, constant CameraUniforms& u) {
    float2 screen = (scenePos + float2(u.scrollX, u.scrollY)) * u.zoom;
    float2 safeViewport = max(u.viewportSize, float2(1.0f, 1.0f));
    float2 ndc;
    ndc.x = (screen.x / safeViewport.x) * 2.0f - 1.0f;
    ndc.y = 1.0f - (screen.y / safeViewport.y) * 2.0f;
    return ndc;
}

inline float3 applyExcalidrawDarkMode(float3 rgb) {
    float3 inv = 0.93f - 0.86f * clamp(rgb, 0.0f, 1.0f);
    float3 rot;
    rot.r = -0.574f * inv.r + 1.430f * inv.g + 0.144f * inv.b;
    rot.g =  0.426f * inv.r + 0.430f * inv.g + 0.144f * inv.b;
    rot.b =  0.426f * inv.r + 1.430f * inv.g - 0.856f * inv.b;
    return clamp(rot, 0.0f, 1.0f);
}

// MARK: - Filled Polygons & Triangles

struct FillVertexOut {
    float4 position [[position]];
    float4 color;
};

vertex FillVertexOut fillVertex(
    const device CanvasVertex* vertices [[buffer(0)]],
    constant CameraUniforms& uniforms [[buffer(1)]],
    uint vid [[vertex_id]]
) {
    CanvasVertex v = vertices[vid];
    bool darkMode = (uniforms.gridMode & 0x100u) != 0u;
    FillVertexOut out;
    out.position = float4(sceneToNDC(v.position, uniforms), 0.0f, 1.0f);
    out.color = darkMode ? float4(applyExcalidrawDarkMode(v.color.rgb), v.color.a) : v.color;
    return out;
}

fragment float4 fillFragment(FillVertexOut in [[stage_in]]) {
    float a = clamp(in.color.a, 0.0f, 1.0f);
    return float4(in.color.rgb * a, a);
}

// MARK: - Anti-Aliased Extruded Stroke Ribbons, Variable-Width Freedraw, & Round Caps

struct StrokeVertexOut {
    float4 position [[position]];
    float4 color;
    float2 radialPx;
    float signedDistPx;
    float halfWidthPx;
    float thinFade;
    uint flags [[flat]];
};

vertex StrokeVertexOut strokeVertex(
    const device CanvasVertex* vertices [[buffer(0)]],
    constant CameraUniforms& uniforms [[buffer(1)]],
    uint vid [[vertex_id]]
) {
    CanvasVertex v = vertices[vid];
    bool darkMode = (uniforms.gridMode & 0x100u) != 0u;
    StrokeVertexOut out;
    out.color = darkMode ? float4(applyExcalidrawDarkMode(v.color.rgb), v.color.a) : v.color;
    out.flags = v.flags;

    float scalePx = max(uniforms.zoom * uniforms.pixelScale, 0.001f);
    float aaScenePad = 1.15f / scalePx;

    if (v.flags == 1u || v.flags == 2u) {
        float trueHalfWidth = max(v.halfWidth, 0.0001f);
        float minVisibleHalfWidth = 0.5f / scalePx;
        float effectiveHalfWidth = max(trueHalfWidth, minVisibleHalfWidth);
        float extraExpand = (effectiveHalfWidth - trueHalfWidth) + aaScenePad;
        float2 expandedPos = v.position + v.uv * extraExpand;

        out.position = float4(sceneToNDC(expandedPos, uniforms), 0.0f, 1.0f);
        out.halfWidthPx = effectiveHalfWidth * scalePx;
        out.signedDistPx = v.edgeDistance * (effectiveHalfWidth + aaScenePad) * scalePx;
        out.radialPx = v.uv * (effectiveHalfWidth + aaScenePad) * scalePx;
        out.thinFade = clamp((trueHalfWidth * scalePx) / 0.5f, 0.12f, 1.0f);
    } else {
        out.position = float4(sceneToNDC(v.position, uniforms), 0.0f, 1.0f);
        out.halfWidthPx = 1.0f;
        out.signedDistPx = 0.0f;
        out.radialPx = float2(0.0f, 0.0f);
        out.thinFade = 1.0f;
    }

    return out;
}

fragment float4 strokeFragment(StrokeVertexOut in [[stage_in]]) {
    float coverage = 1.0f;
    if (in.flags == 1u) {
        float distPx = abs(in.signedDistPx);
        coverage = 1.0f - smoothstep(in.halfWidthPx - 0.55f, in.halfWidthPx + 0.55f, distPx);
    } else if (in.flags == 2u) {
        float distPx = length(in.radialPx);
        coverage = 1.0f - smoothstep(in.halfWidthPx - 0.55f, in.halfWidthPx + 0.55f, distPx);
    }

    float a = clamp(in.color.a * coverage * in.thinFade, 0.0f, 1.0f);
    if (a <= 0.001f) {
        discard_fragment();
    }
    return float4(in.color.rgb * a, a);
}

// MARK: - Subtle Dot / Line Background Grid

struct GridVertexOut {
    float4 position [[position]];
};

vertex GridVertexOut gridVertex(uint vid [[vertex_id]]) {
    float2 positions[3] = {
        float2(-1.0f, -1.0f),
        float2( 3.0f, -1.0f),
        float2(-1.0f,  3.0f)
    };
    GridVertexOut out;
    out.position = float4(positions[vid], 0.0f, 1.0f);
    return out;
}

fragment float4 gridFragment(
    GridVertexOut in [[stage_in]],
    constant CameraUniforms& uniforms [[buffer(1)]]
) {
    uint mode = uniforms.gridMode & 0xFFu;
    if (mode == 0u) {
        discard_fragment();
    }

    float pixelScale = max(uniforms.pixelScale, 1.0f);
    float zoom = max(uniforms.zoom, 0.001f);
    float2 screenPt = in.position.xy / pixelScale;
    float2 scenePos = (screenPt / zoom) - float2(uniforms.scrollX, uniforms.scrollY);

    // Adapt grid spacing dynamically when zoomed out to prevent aliasing/moire.
    float spacing = max(uniforms.gridSpacing, 4.0f);
    for (int i = 0; i < 6; ++i) {
        if (spacing * zoom < 14.0f) {
            spacing *= 2.0f;
        }
    }

    float2 nearest = round(scenePos / spacing) * spacing;
    float2 deltaPx = abs(scenePos - nearest) * zoom * pixelScale;

    float coverage = 0.0f;
    if (mode == 1u) {
        // Subtle Excalidraw dot grid
        float distPx = length(deltaPx);
        float radiusPx = max(1.0f, 1.15f * pixelScale);
        coverage = 1.0f - smoothstep(radiusPx - 0.55f, radiusPx + 0.55f, distPx);
    } else if (mode == 2u) {
        // Subtle crisp line grid
        float minDistPx = min(deltaPx.x, deltaPx.y);
        float halfLinePx = max(0.5f, 0.5f * pixelScale * 0.65f);
        coverage = 1.0f - smoothstep(halfLinePx - 0.5f, halfLinePx + 0.5f, minDistPx);
    }

    float a = clamp(uniforms.gridColor.a * coverage, 0.0f, 1.0f);
    if (a <= 0.001f) {
        discard_fragment();
    }
    return float4(uniforms.gridColor.rgb * a, a);
}

// MARK: - Textured Quads (CoreText Labels & Embedded Images)

struct TexturedVertexOut {
    float4 position [[position]];
    float2 uv;
    float4 color;
    uint flags [[flat]];
};

vertex TexturedVertexOut texturedVertex(
    const device CanvasVertex* vertices [[buffer(0)]],
    constant CameraUniforms& uniforms [[buffer(1)]],
    uint vid [[vertex_id]]
) {
    CanvasVertex v = vertices[vid];
    bool darkMode = (uniforms.gridMode & 0x100u) != 0u;
    TexturedVertexOut out;
    out.position = float4(sceneToNDC(v.position, uniforms), 0.0f, 1.0f);
    out.uv = v.uv;
    // Transform single-channel CoreText glyph masks (flags == 4u) in dark mode while keeping raster images untouched.
    out.color = (darkMode && v.flags == 4u)
        ? float4(applyExcalidrawDarkMode(v.color.rgb), v.color.a)
        : v.color;
    out.flags = v.flags;
    return out;
}

fragment float4 texturedFragment(
    TexturedVertexOut in [[stage_in]],
    texture2d<float> tex [[texture(0)]],
    sampler texSampler [[sampler(0)]]
) {
    float4 sampleColor = tex.sample(texSampler, in.uv);
    if (in.flags == 4u) {
        // Single-channel .r8Unorm CoreText glyph alpha mask tinted by vertex color.
        float a = clamp(in.color.a * sampleColor.r, 0.0f, 1.0f);
        if (a <= 0.001f) {
            discard_fragment();
        }
        return float4(in.color.rgb * a, a);
    }
    // CoreGraphics premultipliedLast RGBA8 image textures.
    float tintAlpha = clamp(in.color.a, 0.0f, 1.0f);
    float4 result = float4(sampleColor.rgb * in.color.rgb * tintAlpha, sampleColor.a * tintAlpha);
    if (result.a <= 0.001f) {
        discard_fragment();
    }
    return result;
}
"""#
}
