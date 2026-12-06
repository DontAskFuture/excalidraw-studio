import CoreGraphics
import ExcalidrawCore
import ExcalidrawRenderer
import Foundation
import ImageIO
import Metal
import MetalKit
import simd
import Testing

@Suite("ExcalidrawRendererTests")
struct ExcalidrawRendererTests {

    // MARK: - Struct Memory Layout Parity (Swift <-> MSL)

    @Test func vertexAndUniformStructMemoryLayoutsMatchMSL() {
        #expect(MemoryLayout<CanvasVertex>.stride == 48)
        #expect(MemoryLayout<CanvasVertex>.alignment == 16)
        #expect(MemoryLayout<CanvasVertex>.offset(of: \.color) == 0)
        #expect(MemoryLayout<CanvasVertex>.offset(of: \.position) == 16)
        #expect(MemoryLayout<CanvasVertex>.offset(of: \.uv) == 24)
        #expect(MemoryLayout<CanvasVertex>.offset(of: \.edgeDistance) == 32)
        #expect(MemoryLayout<CanvasVertex>.offset(of: \.halfWidth) == 36)
        #expect(MemoryLayout<CanvasVertex>.offset(of: \.flags) == 40)
        #expect(MemoryLayout<CanvasVertex>.offset(of: \.padding) == 44)

        #expect(MemoryLayout<CameraUniforms>.stride == 64)
        #expect(MemoryLayout<CameraUniforms>.alignment == 16)
        #expect(MemoryLayout<CameraUniforms>.offset(of: \.viewportSize) == 0)
        #expect(MemoryLayout<CameraUniforms>.offset(of: \.scrollX) == 8)
        #expect(MemoryLayout<CameraUniforms>.offset(of: \.scrollY) == 12)
        #expect(MemoryLayout<CameraUniforms>.offset(of: \.zoom) == 16)
        #expect(MemoryLayout<CameraUniforms>.offset(of: \.pixelScale) == 20)
        #expect(MemoryLayout<CameraUniforms>.offset(of: \.gridSpacing) == 24)
        #expect(MemoryLayout<CameraUniforms>.offset(of: \.gridMode) == 28)
        #expect(MemoryLayout<CameraUniforms>.offset(of: \.gridColor) == 32)
        #expect(MemoryLayout<CameraUniforms>.offset(of: \.backgroundColor) == 48)
    }

    // MARK: - Color Parsing Tests

    @Test func colorHexAndCSSParsing() throws {
        // 6-digit hex
        let blue = try #require(ColorParser.parseRGBA("#1971c2"))
        #expect(abs(Double(blue.x) - 0x19 / 255.0) < 0.002)
        #expect(abs(Double(blue.y) - 0x71 / 255.0) < 0.002)
        #expect(abs(Double(blue.z) - 0xc2 / 255.0) < 0.002)
        #expect(abs(Double(blue.w) - 1.0) < 0.001)

        // 3-digit shorthand hex
        let shortRed = try #require(ColorParser.parseRGBA("#f0a"))
        #expect(abs(Double(shortRed.x) - 1.0) < 0.002)
        #expect(abs(Double(shortRed.y) - 0.0) < 0.002)
        #expect(abs(Double(shortRed.z) - 0xaa / 255.0) < 0.002)

        // 4-digit & 8-digit hex with alpha
        let hex8 = try #require(ColorParser.parseRGBA("#1e1e1e80"))
        #expect(abs(Double(hex8.w) - 0x80 / 255.0) < 0.005)

        let hex4 = try #require(ColorParser.parseRGBA("#0f08"))
        #expect(abs(Double(hex4.y) - 1.0) < 0.002)
        #expect(abs(Double(hex4.w) - 0x88 / 255.0) < 0.005)

        // rgb() / rgba()
        let rgba = try #require(ColorParser.parseRGBA("rgba(255, 128, 0, 0.5)"))
        #expect(abs(Double(rgba.x) - 1.0) < 0.002)
        #expect(abs(Double(rgba.y) - 128.0 / 255.0) < 0.005)
        #expect(abs(Double(rgba.w) - 0.5) < 0.002)

        // Transparent / none / empty
        #expect(ColorParser.parseRGBA("transparent") == nil)
        #expect(ColorParser.parseRGBA("none") == nil)
        #expect(ColorParser.parseRGBA("") == nil)
        #expect(ColorParser.isTransparent("transparent"))
        #expect(ColorParser.isTransparent("#00000000"))
        #expect(!ColorParser.isTransparent("#e7f5ff"))

        // Opacity scaling
        let faded = ColorParser.parseRGBA("#ff0000", opacityPercent: 40)
        #expect(abs(Double(faded.x) - 1.0) < 0.002)
        #expect(abs(Double(faded.w) - 0.4) < 0.002)
    }

    // MARK: - Tessellator Polygon, Stroke, Freedraw & Selection Tests

    @Test func convexAndConcavePolygonEarClippingTriangulation() {
        let color = SIMD4<Float>(0.2, 0.5, 0.9, 1.0)

        // Convex square -> 2 triangles = 6 vertices.
        let square: [SIMD2<Float>] = [
            SIMD2(0, 0), SIMD2(100, 0), SIMD2(100, 80), SIMD2(0, 80)
        ]
        let squareVerts = Tessellator.triangulatePolygon(square, color: color)
        #expect(squareVerts.count == 6)
        assertFiniteBounds(squareVerts, minX: 0, maxX: 100, minY: 0, maxY: 80)

        // Concave L-shape (6 vertices) -> 4 triangles = 12 vertices, exact area = 100*100 - 60*60 = 6400.
        let lShape: [SIMD2<Float>] = [
            SIMD2(0, 0),
            SIMD2(100, 0),
            SIMD2(100, 40),
            SIMD2(40, 40),
            SIMD2(40, 100),
            SIMD2(0, 100),
        ]
        let lVerts = Tessellator.triangulatePolygon(lShape, color: color)
        #expect(lVerts.count == 12)
        assertFiniteBounds(lVerts, minX: 0, maxX: 100, minY: 0, maxY: 100)

        var totalArea: Float = 0
        for i in stride(from: 0, to: lVerts.count, by: 3) {
            let a = lVerts[i].position
            let b = lVerts[i + 1].position
            let c = lVerts[i + 2].position
            totalArea += abs((b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)) * 0.5
        }
        #expect(abs(totalArea - 6400.0) < 0.5)
    }

    @Test func polylineMiterBevelAndDashedSubdivision() {
        let color = SIMD4<Float>(0.1, 0.1, 0.1, 1.0)

        // Sharp hairpin corner verifies miter clamping -> bevel + round wedge without exploding coordinates.
        let hairpin: [SIMD2<Float>] = [
            SIMD2(0, 0),
            SIMD2(100, 0),
            SIMD2(10, 4),
        ]
        let verts = Tessellator.tessellatePolyline(hairpin, width: 4.0, color: color, closed: false)
        #expect(verts.count > 12)
        #expect(verts.count % 3 == 0)
        assertFiniteBounds(verts, minX: -20, maxX: 120, minY: -20, maxY: 25)

        // Dashed polyline subdivision produces multiple disjoint dashes.
        let line: [SIMD2<Float>] = [SIMD2(0, 0), SIMD2(200, 0)]
        let dashes = Tessellator.subdivideDashedPolyline(line, strokeStyle: "dashed", strokeWidth: 2.0, closed: false)
        #expect(dashes.count > 5)
        for dash in dashes {
            #expect(dash.count >= 2)
        }
    }

    @Test func variableWidthFreedrawRibbonTriangulation() {
        let color = SIMD4<Float>(0.1, 0.2, 0.8, 0.9)
        let points: [SIMD2<Float>] = [
            SIMD2(0, 0),
            SIMD2(15, 6),
            SIMD2(35, 18),
            SIMD2(60, 12),
            SIMD2(85, 22),
        ]
        let halfWidths: [Float] = [0.8, 2.5, 5.0, 3.2, 0.9]
        let verts = Tessellator.tessellateFreedrawRibbon(
            points: points,
            halfWidths: halfWidths,
            color: color,
            capSegments: 8
        )

        // 4 segments * 6 ribbon vertices + 2 semicircular caps * 8 * 3 vertices = 24 + 48 = 72.
        #expect(verts.count == 72)
        #expect(verts.count % 3 == 0)
        assertFiniteBounds(verts, minX: -10, maxX: 95, minY: -10, maxY: 35)

        // Verify variable half-width actually propagated into vertex attributes.
        let ribbonVerts = verts.filter { $0.flags == CanvasVertex.Flags.strokeRibbon.rawValue }
        let minHW = ribbonVerts.map(\.halfWidth).min() ?? 0
        let maxHW = ribbonVerts.map(\.halfWidth).max() ?? 0
        #expect(abs(minHW - 0.8) < 0.01)
        #expect(abs(maxHW - 5.0) < 0.01)
    }

    @Test func selectionHandlesAndOverlayGeometry() throws {
        let rect = ExcalidrawElement.makeRectangle(
            id: "r1",
            x: 100,
            y: 50,
            width: 200,
            height: 120,
            strokeColor: "#1971c2",
            backgroundColor: "#e7f5ff",
            seed: 42
        )

        let bounds = ElementGeometry.rotatedBoundingBox(of: rect)
        let handles = Tessellator.selectionHandlePositions(for: bounds, zoom: 1.0)
        // 8 resize handles + 1 rotation handle = 9 total.
        #expect(handles.count == 9)
        #expect(handles.contains(where: { $0.kind == .topLeft }))
        #expect(handles.contains(where: { $0.kind == .bottomRight }))
        #expect(handles.contains(where: { $0.kind == .rotation }))

        // Rotation handle sits above the top edge.
        let topHandle = try #require(handles.first(where: { $0.kind == .top })).position
        let rotHandle = try #require(handles.first(where: { $0.kind == .rotation })).position
        #expect(rotHandle.y < topHandle.y)
        #expect(abs(rotHandle.x - topHandle.x) < 0.01)

        let selectionMesh = Tessellator.tessellateSelection(
            elements: [rect],
            selectedIDs: ["r1"],
            zoom: 2.0,
            marqueeRect: CGRect(x: 10, y: 10, width: 80, height: 60)
        )
        #expect(selectionMesh.fillVertices.count > 0)
        #expect(selectionMesh.strokeVertices.count > 0)
        #expect(selectionMesh.fillVertices.count % 3 == 0)
        #expect(selectionMesh.strokeVertices.count % 3 == 0)
        assertAllVerticesFinite(selectionMesh.fillVertices)
        assertAllVerticesFinite(selectionMesh.strokeVertices)
    }

    @Test func tessellatingAllExcalidrawShapeTypesProducesValidMeshes() {
        let doc = makeRichTestDocument()
        for el in doc.activeElements where el.type != .text && el.type != .image {
            let mesh = Tessellator.tessellate(element: el)
            #expect(mesh.totalVertexCount > 0)
            #expect(mesh.fillVertices.count % 3 == 0)
            #expect(mesh.strokeVertices.count % 3 == 0)
            assertAllVerticesFinite(mesh.fillVertices)
            assertAllVerticesFinite(mesh.strokeVertices)
        }
    }

    // MARK: - CoreGraphics PNG & SVG Snapshot Renderer Tests

    @Test func canvasSnapshotRendererProducesValidPNGAndSVGForMultiElementScene() throws {
        let doc = makeRichTestDocument()

        // 1. PNG rendering verification
        let pngData = try #require(CanvasSnapshotRenderer.renderPNG(document: doc, scale: 2.0, padding: 32.0))
        #expect(pngData.count > 512)

        // Verify exact 8-byte PNG signature.
        let pngMagic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        #expect(Array(pngData.prefix(8)) == pngMagic)

        // Decode PNG back via ImageIO and check dimensions & non-blank pixel content.
        let source = try #require(CGImageSourceCreateWithData(pngData as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(decoded.width > 400)
        #expect(decoded.height > 250)
        #expect(imageContainsNonBackgroundPixels(decoded))

        // 2. SVG rendering verification
        let svg = CanvasSnapshotRenderer.renderSVG(document: doc, padding: 32.0)
        #expect(svg.contains("<svg "))
        #expect(svg.contains("viewBox="))
        #expect(svg.contains("<path "))
        #expect(svg.contains("<text "))
        #expect(svg.contains("API &amp; Gateway")) // XML escaping verified
        #expect(svg.contains("Route?"))
        #expect(svg.contains("Database"))
        #expect(svg.contains("HTTP/2"))

        // Validate SVG XML is strictly well-formed via Foundation XMLParser.
        let xmlData = try #require(svg.data(using: .utf8))
        let parser = XMLParser(data: xmlData)
        #expect(parser.parse())
    }

    @Test func canvasSnapshotRendererHandlesEmptyDocumentCleanly() throws {
        let empty = ExcalidrawDocument.empty()
        let png = try #require(CanvasSnapshotRenderer.renderPNG(document: empty, scale: 1.0, padding: 16.0))
        #expect(png.count > 64)
        let svg = CanvasSnapshotRenderer.renderSVG(document: empty)
        #expect(svg.contains("<svg "))
        #expect(XMLParser(data: Data(svg.utf8)).parse())
    }

    // MARK: - Metal Shader Compilation, Offscreen GPU Rendering & Dirty-Flag Caching

    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
    func metalShaderLibraryCompilesCleanly() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let library = try device.makeLibrary(source: ShaderSources.metalSource, options: nil)
        let names = Set(library.functionNames)
        let expected: Set<String> = [
            "fillVertex", "fillFragment",
            "strokeVertex", "strokeFragment",
            "gridVertex", "gridFragment",
            "texturedVertex", "texturedFragment",
        ]
        #expect(expected.isSubset(of: names))
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
    @MainActor
    func metalCanvasRendererOffscreenRenderAndVertexCacheReuse() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let renderer = try #require(MetalCanvasRenderer(device: device))
        renderer.gridMode = .dots

        var doc = makeRichTestDocument()
        var camera = CanvasCamera()
        let viewport = CGSize(width: 800, height: 500)
        if let bounds = ElementGeometry.sceneBounds(of: doc.activeElements) {
            camera.fit(bounds: bounds, viewportSize: viewport, padding: 40)
        }

        let draft = ExcalidrawElement.makeRectangle(
            id: "draft-preview",
            x: 20,
            y: 20,
            width: 80,
            height: 40,
            strokeColor: "#e03131",
            backgroundColor: "#fff5f5",
            seed: 999
        )

        // Frame 1: cold cache -> tessellates all vector elements once.
        let tex1 = try #require(
            renderer.renderToTexture(
                document: doc,
                camera: camera,
                size: viewport,
                scale: 2.0,
                selectedIDs: ["rect-api"],
                draftElement: draft
            )
        )
        #expect(tex1.width == 1600)
        #expect(tex1.height == 1000)
        #expect(metalTextureContainsNonWhitePixels(tex1))

        let missesAfterFrame1 = renderer.cacheMissCount
        let cachedCount = renderer.cachedElementCount
        #expect(cachedCount >= 5)
        #expect(missesAfterFrame1 == cachedCount)
        #expect(renderer.cacheHitCount == 0)
        #expect(renderer.textTextureCache.cachedTextCount >= 3)

        // Frame 2: pan + zoom camera -> ZERO re-tessellations (100% cache hit).
        camera.pan(screenDelta: CGSize(width: 30, height: -20))
        camera.zoomAt(screenPoint: CGPoint(x: 400, y: 250), factor: 1.25)
        let tex2 = try #require(
            renderer.renderToTexture(
                document: doc,
                camera: camera,
                size: viewport,
                scale: 2.0,
                selectedIDs: ["rect-api"]
            )
        )
        #expect(tex2.width == 1600)
        #expect(renderer.cacheMissCount == missesAfterFrame1)
        #expect(renderer.cacheHitCount == cachedCount)

        // Frame 3: bump version of exactly one element -> only 1 cache miss.
        if let idx = doc.elements.firstIndex(where: { $0.id == "rect-api" }) {
            doc.elements[idx].x += 12
            doc.elements[idx].bumpVersion()
        }
        _ = renderer.renderToTexture(document: doc, camera: camera, size: viewport, scale: 2.0)
        #expect(renderer.cacheMissCount == missesAfterFrame1 + 1)
        #expect(renderer.cacheHitCount == cachedCount + (cachedCount - 1))
    }

    @Test
    @MainActor
    func boundSquareTextCentersAccuratelyAndHidesDuringInlineEditing() throws {
        let rect = ExcalidrawElement.makeRectangle(
            id: "square-1",
            x: 100,
            y: 120,
            width: 180,
            height: 120,
            strokeColor: "#1e1e1e",
            backgroundColor: "#a5d8ff",
            fillStyle: FillStyle.solid.rawValue
        )
        let label = ExcalidrawElement.makeText(
            id: "label-1",
            text: "API Gateway\nService",
            x: 100,
            y: 120,
            strokeColor: "#1e1e1e",
            fontSize: 20,
            fontFamily: 5,
            textAlign: TextAlign.center.rawValue,
            verticalAlign: VerticalAlign.middle.rawValue,
            containerId: "square-1"
        )
        let byID = [rect.id: rect, label.id: label]
        let layout = try #require(Tessellator.resolveTextLayout(for: label, elementsByID: byID))
        let box = ElementGeometry.boundingBox(of: rect)

        #expect(abs(layout.contentRect.midX - box.midX) < 0.01)
        #expect(abs(layout.contentRect.midY - box.midY) < 0.01)
        #expect(layout.textAlign == "center")

        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let renderer = try #require(MetalCanvasRenderer(device: device))
        var doc = ExcalidrawDocument.empty()
        doc.elements = [rect, label]

        // Hide the label while editing in place -> text texture cache stays empty while rect renders.
        renderer.hiddenElementIDs = [label.id]
        let tex = try #require(
            renderer.renderToTexture(
                document: doc,
                camera: CanvasCamera(scrollX: 0, scrollY: 0, zoom: 1.0),
                size: CGSize(width: 400, height: 320),
                scale: 1.0
            )
        )
        #expect(metalTextureContainsNonWhitePixels(tex))
        #expect(renderer.textTextureCache.cachedTextCount == 0)

        // Unhide after commit -> bound label rasterizes into the text texture cache.
        renderer.hiddenElementIDs = []
        _ = renderer.renderToTexture(
            document: doc,
            camera: CanvasCamera(scrollX: 0, scrollY: 0, zoom: 1.0),
            size: CGSize(width: 400, height: 320),
            scale: 1.0
        )
        #expect(renderer.textTextureCache.cachedTextCount == 1)
    }

    @Test
    @MainActor
    func gpuLiveDragTranslatesElementsWithZeroCacheMisses() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let renderer = try #require(MetalCanvasRenderer(device: device))
        let doc = makeRichTestDocument()
        let camera = CanvasCamera(scrollX: 0, scrollY: 0, zoom: 1.0)
        let viewport = CGSize(width: 800, height: 500)

        // Warm caches on frame 1.
        _ = try #require(renderer.renderToTexture(document: doc, camera: camera, size: viewport, scale: 1.0))
        let missesAfterWarm = renderer.cacheMissCount
        let cachedCount = renderer.cachedElementCount
        #expect(cachedCount >= 5)

        // Simulate 10 drag frames moving rect-api + its bound label purely on the GPU.
        renderer.activeDragElementIDs = ["rect-api", "txt-api"]
        for step in 1...10 {
            renderer.activeDragOffset = SIMD2<Float>(Float(step) * 8.0, Float(step) * 5.0)
            let tex = try #require(
                renderer.renderToTexture(
                    document: doc,
                    camera: camera,
                    size: viewport,
                    scale: 1.0,
                    selectedIDs: ["rect-api"]
                )
            )
            #expect(metalTextureContainsNonWhitePixels(tex))
        }

        // Zero re-tessellations or MTLBuffer allocations occurred across all 10 drag frames.
        #expect(renderer.cacheMissCount == missesAfterWarm)
        #expect(renderer.cacheHitCount == cachedCount * 10)
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
    @MainActor
    func r8UnormGlyphMaskColorReuseAndByteBudgetLRU() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let cache = TextTextureCache(device: device, maxTextEntries: 256, maxTextBytes: 64 * 1024)

        // 1. Single-channel .r8Unorm format (1 byte/px instead of 4 bytes/px RGBA8) and color-independent key reuse.
        let t1 = try #require(
            cache.textureForText(
                "Zero-Copy Metal Text",
                fontFamily: 5,
                fontSize: 20,
                colorHex: "#1971c2",
                textAlign: "center",
                maxWidth: nil,
                rasterScale: 2.0
            )
        )
        #expect(t1.texture.pixelFormat == .r8Unorm)
        #expect(cache.cachedTextCount == 1)
        let bytesForOne = cache.currentTextBytes
        #expect(bytesForOne == t1.texture.width * t1.texture.height)

        let t2 = try #require(
            cache.textureForText(
                "Zero-Copy Metal Text",
                fontFamily: 5,
                fontSize: 20,
                colorHex: "#e03131",
                textAlign: "center",
                maxWidth: nil,
                rasterScale: 2.0
            )
        )
        #expect(cache.cachedTextCount == 1)
        #expect(t1.texture === t2.texture)

        // 2. Byte-budget LRU eviction strictly caps resident glyph bytes <= maxTextBytes.
        for i in 0..<25 {
            _ = cache.textureForText(
                "Label Number \(i) With Distinct Glyphs",
                fontFamily: 2,
                fontSize: 22,
                colorHex: "#1e1e1e",
                textAlign: "left",
                maxWidth: nil,
                rasterScale: 2.0
            )
        }
        #expect(cache.currentTextBytes <= cache.maxTextBytes)
        #expect(cache.cachedTextCount >= 1)
        #expect(cache.cachedTextCount < 10)
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
    @MainActor
    func onDemandMTKViewBatchedArenaIncrementalFreedrawAndVolatilePurge() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let renderer = try #require(MetalCanvasRenderer(device: device))

        // 1. Demand-driven MTKView starts paused (0% idle CPU) and promotes to 120Hz only while interactive.
        let mtkView = MTKView(frame: CGRect(x: 0, y: 0, width: 400, height: 300), device: device)
        renderer.configure(mtkView: mtkView, preferredFramesPerSecond: 120)
        #expect(mtkView.isPaused == true)
        #expect(mtkView.enableSetNeedsDisplay == true)
        #expect(renderer.isInteractiveLoopActive == false)

        renderer.setInteractiveRendering(true)
        #expect(mtkView.isPaused == false)
        #expect(mtkView.enableSetNeedsDisplay == false)
        #expect(renderer.isInteractiveLoopActive == true)

        renderer.setInteractiveRendering(false)
        #expect(mtkView.isPaused == true)
        #expect(mtkView.enableSetNeedsDisplay == true)
        #expect(renderer.isInteractiveLoopActive == false)

        // 2. Unified static vector arena + O(1) incremental live freedraw ink render cleanly on GPU.
        let doc = makeRichTestDocument()
        let camera = CanvasCamera(scrollX: 0, scrollY: 0, zoom: 1.0)
        let viewport = CGSize(width: 800, height: 500)
        _ = try #require(renderer.renderToTexture(document: doc, camera: camera, size: viewport, scale: 1.0))
        #expect(renderer.staticArenaBufferLength > 0)
        #expect(renderer.textTextureCache.currentTextBytes > 0)

        renderer.beginLiveFreedraw(
            at: CGPoint(x: 40, y: 40),
            pressure: 0.6,
            strokeColorHex: "#e03131",
            strokeWidth: 4.0,
            opacity: 100.0,
            simulatePressure: true
        )
        let initialVerts = renderer.liveFreedrawVertexCount
        #expect(initialVerts > 0)
        for step in 1...12 {
            renderer.appendLiveFreedrawPoint(
                CGPoint(x: 40.0 + CGFloat(step) * 18.0, y: 40.0 + CGFloat(step) * 9.0),
                pressure: 0.7,
                simulatePressure: true
            )
        }
        #expect(renderer.liveFreedrawVertexCount > initialVerts)

        let inkOnlyTex = try #require(
            renderer.renderToTexture(
                document: .empty(),
                camera: camera,
                size: CGSize(width: 400, height: 260),
                scale: 1.0
            )
        )
        #expect(metalTextureContainsNonWhitePixels(inkOnlyTex))
        renderer.clearLiveFreedraw()
        #expect(renderer.liveFreedrawVertexCount == 0)

        // 3. Volatile purge releases all GPU arenas, cached vertices, and textures immediately.
        renderer.purgeVolatileMemory()
        #expect(renderer.staticArenaBufferLength == 0)
        #expect(renderer.cachedElementCount == 0)
        #expect(renderer.textTextureCache.currentTextBytes == 0)

        let recoveredTex = try #require(
            renderer.renderToTexture(document: doc, camera: camera, size: viewport, scale: 1.0)
        )
        #expect(metalTextureContainsNonWhitePixels(recoveredTex))
        #expect(renderer.staticArenaBufferLength > 0)
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
    @MainActor
    func linearSelectionRendersVertexAndMidpointBendHandlesForCurvedLines() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let renderer = try #require(MetalCanvasRenderer(device: device))

        let curvedLine = ExcalidrawElement.makeLine(
            id: "curve-1",
            x: 60,
            y: 160,
            points: [[0, 0], [110, -75], [220, 0]],
            strokeColor: "#1971c2",
            strokeWidth: 2,
            roundness: .proportional,
            seed: 55
        )
        let selectionMesh = Tessellator.tessellateSelection(
            elements: [curvedLine],
            selectedIDs: [curvedLine.id],
            zoom: 1.0,
            focusedLinearPointIndex: 1
        )
        #expect(selectionMesh.strokeVertices.count > 60)
        #expect(selectionMesh.strokeVertices.count % 3 == 0)
        assertAllVerticesFinite(selectionMesh.strokeVertices)

        renderer.focusedLinearPointIndex = 1
        let tex = try #require(
            renderer.renderToTexture(
                document: ExcalidrawDocument(elements: [curvedLine]),
                camera: CanvasCamera(scrollX: 0, scrollY: 0, zoom: 1.0),
                size: CGSize(width: 360, height: 260),
                scale: 1.0,
                selectedIDs: [curvedLine.id]
            )
        )
        #expect(metalTextureContainsNonWhitePixels(tex))
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
    @MainActor
    func darkModeColorTransformMetalGPUAndSnapshots() throws {
        // 1. Exact web-Excalidraw invert(93%) hue-rotate(180deg) parity & invertibility.
        #expect(ColorParser.darkModeHex("#ffffff") == "#121212")
        #expect(ColorParser.darkModeHex("#1e1e1e") == "#d3d3d3")

        for sampleHex in ["#1971c2", "#fff9db", "#e7f5ff", "#ebfbee"] {
            let original = try #require(ColorParser.parseRGBA(sampleHex))
            let dark = ColorParser.applyDarkMode(original)
            let restored = ColorParser.unapplyDarkMode(dark)
            #expect(abs(restored.x - original.x) < 0.01)
            #expect(abs(restored.y - original.y) < 0.01)
            #expect(abs(restored.z - original.z) < 0.01)
        }
        // Saturated crimson stays bright coral-red in Dark Mode (never cyan).
        let darkRed = ColorParser.applyDarkMode(try #require(ColorParser.parseRGBA("#e03131")))
        #expect(darkRed.x > 0.9 && darkRed.x > darkRed.y + 0.3)

        // Any in-gamut dark canvas background chosen in the ColorPicker while in Dark Mode maps back identically.
        for darkBgHex in ["#121212", "#161718", "#1e1c13", "#121e27", "#282230"] {
            let picked = try #require(ColorParser.parseRGBA(darkBgHex))
            let canonicalLight = ColorParser.unapplyDarkMode(picked)
            let rerendered = ColorParser.applyDarkMode(canonicalLight)
            #expect(abs(rerendered.x - picked.x) < 0.01)
            #expect(abs(rerendered.y - picked.y) < 0.01)
            #expect(abs(rerendered.z - picked.z) < 0.01)
        }

        // 2. Metal GPU toggle from Light -> Dark incurs ZERO cache misses and renders #121212 background + bright strokes.
        let device = try #require(MTLCreateSystemDefaultDevice())
        let renderer = try #require(MetalCanvasRenderer(device: device))
        renderer.gridMode = .dots

        let doc = makeRichTestDocument()
        let camera = CanvasCamera(scrollX: 0, scrollY: 0, zoom: 1.0)
        let viewport = CGSize(width: 600, height: 400)

        renderer.isDarkMode = false
        let lightTex = try #require(renderer.renderToTexture(document: doc, camera: camera, size: viewport, scale: 1.0))
        let missesAfterLight = renderer.cacheMissCount

        renderer.isDarkMode = true
        let darkTex = try #require(renderer.renderToTexture(document: doc, camera: camera, size: viewport, scale: 1.0))
        // Toggling dark mode is pure GPU shader work -> 0 re-tessellations.
        #expect(renderer.cacheMissCount == missesAfterLight)

        // Inspect corner background pixel (0, 0) in BGRA8Unorm: light ~255 vs dark ~18 (#121212).
        var lightCorner = [UInt8](repeating: 0, count: 4)
        lightTex.getBytes(&lightCorner, bytesPerRow: 4, from: MTLRegionMake2D(2, 2, 1, 1), mipmapLevel: 0)
        var darkCorner = [UInt8](repeating: 0, count: 4)
        darkTex.getBytes(&darkCorner, bytesPerRow: 4, from: MTLRegionMake2D(2, 2, 1, 1), mipmapLevel: 0)
        #expect(lightCorner[0] > 240 && lightCorner[1] > 240 && lightCorner[2] > 240)
        #expect(darkCorner[0] < 35 && darkCorner[1] < 35 && darkCorner[2] < 35)

        // 3. Dark mode SVG & PNG snapshot export transform colors while leaving source document unchanged.
        let darkSVG = CanvasSnapshotRenderer.renderSVG(document: doc, padding: 24.0, darkMode: true)
        #expect(darkSVG.contains("fill=\"#121212\""))
        #expect(doc.appState.viewBackgroundColor == "#ffffff")
        let darkPNG = try #require(CanvasSnapshotRenderer.renderPNG(document: doc, scale: 1.0, padding: 24.0, darkMode: true))
        #expect(darkPNG.count > 256)
    }

    // MARK: - Fixtures & Pixel Inspection Helpers

    private func makeRichTestDocument() -> ExcalidrawDocument {
        var rect = ExcalidrawElement.makeRectangle(
            id: "rect-api",
            x: 60,
            y: 80,
            width: 180,
            height: 90,
            strokeColor: "#1971c2",
            backgroundColor: "#e7f5ff",
            fillStyle: FillStyle.solid.rawValue,
            strokeWidth: 2,
            roughness: 1,
            seed: 101
        )
        rect.boundElements = [
            BoundElement(id: "txt-api", type: "text"),
            BoundElement(id: "arrow-1", type: "arrow"),
        ]

        let boundText = ExcalidrawElement.makeText(
            id: "txt-api",
            text: "API & Gateway\n(v2)",
            x: 80,
            y: 100,
            strokeColor: "#1971c2",
            fontSize: 18,
            fontFamily: 5,
            textAlign: TextAlign.center.rawValue,
            verticalAlign: VerticalAlign.middle.rawValue,
            containerId: "rect-api",
            seed: 102
        )

        let diamond = ExcalidrawElement.makeDiamond(
            id: "diamond-route",
            x: 320,
            y: 70,
            width: 140,
            height: 110,
            strokeColor: "#e67700",
            backgroundColor: "#fff4e6",
            fillStyle: FillStyle.hachure.rawValue,
            strokeWidth: 2,
            roughness: 1,
            seed: 103
        )

        let diamondText = ExcalidrawElement.makeText(
            id: "txt-route",
            text: "Route?",
            x: 355,
            y: 112,
            strokeColor: "#e67700",
            fontSize: 16,
            textAlign: TextAlign.center.rawValue,
            verticalAlign: VerticalAlign.middle.rawValue,
            containerId: "diamond-route",
            seed: 104
        )

        let ellipse = ExcalidrawElement.makeEllipse(
            id: "ellipse-db",
            x: 540,
            y: 80,
            width: 160,
            height: 90,
            strokeColor: "#2f9e44",
            backgroundColor: "#ebfbee",
            fillStyle: FillStyle.solid.rawValue,
            strokeWidth: 2,
            roughness: 1,
            seed: 105
        )

        let dbText = ExcalidrawElement.makeText(
            id: "txt-db",
            text: "Database",
            x: 575,
            y: 112,
            strokeColor: "#2f9e44",
            fontSize: 16,
            textAlign: TextAlign.center.rawValue,
            verticalAlign: VerticalAlign.middle.rawValue,
            containerId: "ellipse-db",
            seed: 106
        )

        var arrow = ExcalidrawElement.makeArrow(
            id: "arrow-1",
            x: 246,
            y: 125,
            points: [[0, 0], [68, 0]],
            strokeColor: "#495057",
            strokeWidth: 2,
            strokeStyle: StrokeStyle.dashed.rawValue,
            startBinding: ElementBinding(elementId: "rect-api"),
            endBinding: ElementBinding(elementId: "diamond-route"),
            endArrowhead: ArrowheadType.arrow.rawValue,
            seed: 107
        )
        arrow.boundElements = [BoundElement(id: "txt-arrow", type: "text")]

        let arrowLabel = ExcalidrawElement.makeText(
            id: "txt-arrow",
            text: "HTTP/2",
            x: 260,
            y: 115,
            strokeColor: "#495057",
            fontSize: 13,
            textAlign: TextAlign.center.rawValue,
            verticalAlign: VerticalAlign.middle.rawValue,
            containerId: "arrow-1",
            seed: 108
        )

        let freedraw = ExcalidrawElement(
            id: "ink-1",
            type: .freedraw,
            x: 80,
            y: 230,
            width: 240,
            height: 45,
            strokeColor: "#7950f2",
            strokeWidth: 3,
            roughness: 0,
            opacity: 90,
            seed: 109,
            points: [[0, 10], [45, 0], [100, 35], [165, 8], [240, 28]],
            pressures: [0.25, 0.65, 0.95, 0.70, 0.20],
            simulatePressure: false
        )

        let frame = ExcalidrawElement.makeFrame(
            id: "frame-main",
            name: "Core Pipeline",
            x: 30,
            y: 45,
            width: 700,
            height: 260,
            seed: 110
        )

        return ExcalidrawDocument(
            elements: [frame, rect, boundText, diamond, diamondText, ellipse, dbText, arrow, arrowLabel, freedraw],
            appState: ExcalidrawAppState(viewBackgroundColor: "#ffffff")
        )
    }

    private func assertAllVerticesFinite(_ vertices: [CanvasVertex]) {
        for v in vertices {
            #expect(v.position.x.isFinite && v.position.y.isFinite)
            #expect(v.color.x.isFinite && v.color.y.isFinite && v.color.z.isFinite && v.color.w.isFinite)
            #expect(v.uv.x.isFinite && v.uv.y.isFinite)
            #expect(v.edgeDistance.isFinite && v.halfWidth.isFinite)
        }
    }

    private func assertFiniteBounds(
        _ vertices: [CanvasVertex],
        minX: Float,
        maxX: Float,
        minY: Float,
        maxY: Float
    ) {
        assertAllVerticesFinite(vertices)
        for v in vertices {
            #expect(v.position.x >= minX)
            #expect(v.position.x <= maxX)
            #expect(v.position.y >= minY)
            #expect(v.position.y <= maxY)
        }
    }

    private func imageContainsNonBackgroundPixels(_ image: CGImage) -> Bool {
        let w = image.width
        let h = image.height
        let bytesPerRow = w * 4
        var buf = [UInt8](repeating: 255, count: bytesPerRow * h)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &buf,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            return false
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        var nonWhiteCount = 0
        for i in stride(from: 0, to: buf.count, by: 4) {
            if buf[i] < 245 || buf[i + 1] < 245 || buf[i + 2] < 245 {
                nonWhiteCount += 1
                if nonWhiteCount > 200 {
                    return true
                }
            }
        }
        return false
    }

    private func metalTextureContainsNonWhitePixels(_ texture: MTLTexture) -> Bool {
        let w = texture.width
        let h = texture.height
        let bytesPerRow = w * 4
        var buf = [UInt8](repeating: 255, count: bytesPerRow * h)
        texture.getBytes(
            &buf,
            bytesPerRow: bytesPerRow,
            from: MTLRegionMake2D(0, 0, w, h),
            mipmapLevel: 0
        )
        var nonWhiteCount = 0
        for i in stride(from: 0, to: buf.count, by: 4) {
            // BGRA8Unorm
            if buf[i] < 245 || buf[i + 1] < 245 || buf[i + 2] < 245 {
                nonWhiteCount += 1
                if nonWhiteCount > 200 {
                    return true
                }
            }
        }
        return false
    }
}
