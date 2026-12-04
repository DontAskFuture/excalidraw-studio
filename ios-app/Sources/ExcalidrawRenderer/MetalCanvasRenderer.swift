import CoreGraphics
import ExcalidrawCore
import Foundation
import Metal
import MetalKit
import simd

/// High-performance 120Hz Metal 2D vector & CoreText renderer for Excalidraw scenes.
///
/// Key architectural properties:
/// - Compiles embedded MSL (`ShaderSources.metalSource`) at runtime via `device.makeLibrary(source:options:)`.
/// - Caches GPU vertex buffers per element `(id, version, versionNonce)` so static shapes never
///   re-tessellate during 120Hz pan/zoom gestures.
/// - Rasterizes multi-line, container-bound, and arrow-bound text labels cleanly into an LRU
///   CoreText `MTLTexture` cache (`TextTextureCache`) at Retina display scale.
/// - Supports both live `MTKViewDelegate` rendering (120Hz ProMotion on iPadOS / macOS) and
///   direct offscreen `MTLTexture` rendering for testing and GPU snapshots.
@MainActor
public final class MetalCanvasRenderer: NSObject, MTKViewDelegate {

    private struct ElementCacheKey: Hashable {
        let id: String
        let version: Int
        let versionNonce: Int
    }

    private struct CachedElementBuffers {
        let key: ElementCacheKey
        let bounds: CGRect
        let fillBuffer: MTLBuffer?
        let fillVertexCount: Int
        let strokeBuffer: MTLBuffer?
        let strokeVertexCount: Int
    }

    private struct PipelineBundle {
        let pixelFormat: MTLPixelFormat
        let sampleCount: Int
        let grid: MTLRenderPipelineState
        let fill: MTLRenderPipelineState
        let stroke: MTLRenderPipelineState
        let textured: MTLRenderPipelineState
    }

    // MARK: - Public Metal & Cache Properties

    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    public let textTextureCache: TextTextureCache

    private struct TextLayoutCacheKey: Equatable {
        let version: Int
        let versionNonce: Int
        let containerId: String?
        let containerVersion: Int
        let containerVersionNonce: Int
    }

    private struct CachedTextLayout {
        let key: TextLayoutCacheKey
        let layout: ResolvedTextLayout?
    }

    // MARK: - Mutable Scene State (used by MTKViewDelegate draw loop)

    public var document: ExcalidrawDocument = .empty()
    public var camera: CanvasCamera = CanvasCamera()
    public var selectedIDs: Set<String> = []
    public var hiddenElementIDs: Set<String> = []
    /// Element IDs translated purely on the GPU by `activeDragOffset` (zero re-tessellation during drag).
    public var activeDragElementIDs: Set<String> = []
    /// Live scene-space translation applied on the GPU to `activeDragElementIDs` and their selection box.
    public var activeDragOffset: SIMD2<Float> = .zero
    /// Live transient element overrides (used for rubber-banding bound arrows, resizing, or rotating at 120Hz).
    public var transientOverrides: [String: ExcalidrawElement] = [:]
    public var draftElement: ExcalidrawElement?
    public var marqueeRect: CGRect?
    public var gridMode: CanvasGridMode = .none
    public var gridSpacing: Float = 20.0
    public var hoverCursorScenePoint: CGPoint?
    public var hoverCursorRadius: Float = 6.0

    // MARK: - Cache Telemetry (useful for profiling & unit tests)

    public var cachedElementCount: Int { elementCache.count }
    public private(set) var cacheHitCount: Int = 0
    public private(set) var cacheMissCount: Int = 0

    // MARK: - Private State

    private let shaderLibrary: MTLLibrary
    private let samplerState: MTLSamplerState
    private var pipelines: PipelineBundle
    private var elementCache: [String: CachedElementBuffers] = [:]
    private var textLayoutCache: [String: CachedTextLayout] = [:]

    // MARK: - Initialization

    public init?(
        device: MTLDevice? = MTLCreateSystemDefaultDevice(),
        pixelFormat: MTLPixelFormat = .bgra8Unorm,
        sampleCount: Int = 1
    ) {
        guard let device,
              let commandQueue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: ShaderSources.metalSource, options: nil) else {
            return nil
        }

        let samplerDesc = MTLSamplerDescriptor()
        samplerDesc.minFilter = .linear
        samplerDesc.magFilter = .linear
        samplerDesc.mipFilter = .notMipmapped
        samplerDesc.sAddressMode = .clampToEdge
        samplerDesc.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: samplerDesc) else {
            return nil
        }

        guard let bundle = Self.buildPipelines(
            device: device,
            library: library,
            pixelFormat: pixelFormat,
            sampleCount: max(sampleCount, 1)
        ) else {
            return nil
        }

        self.device = device
        self.commandQueue = commandQueue
        self.shaderLibrary = library
        self.samplerState = sampler
        self.pipelines = bundle
        self.textTextureCache = TextTextureCache(device: device)
        super.init()
    }

    // MARK: - MTKView Setup & Scene Binding

    /// Configures an `MTKView` for smooth 120Hz ProMotion rendering bound to this renderer.
    public func configure(mtkView: MTKView, preferredFramesPerSecond: Int = 120) {
        mtkView.device = device
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.depthStencilPixelFormat = .invalid
        mtkView.framebufferOnly = true
        mtkView.preferredFramesPerSecond = preferredFramesPerSecond
        mtkView.enableSetNeedsDisplay = false
        mtkView.isPaused = false
        mtkView.delegate = self
        ensurePipelines(pixelFormat: mtkView.colorPixelFormat, sampleCount: mtkView.sampleCount)
    }

    /// Atomically updates all scene properties consumed on the next `MTKViewDelegate` frame.
    public func updateScene(
        document: ExcalidrawDocument,
        camera: CanvasCamera,
        selectedIDs: Set<String> = [],
        draftElement: ExcalidrawElement? = nil,
        marqueeRect: CGRect? = nil,
        hiddenElementIDs: Set<String> = []
    ) {
        self.document = document
        self.camera = camera
        self.selectedIDs = selectedIDs
        self.draftElement = draftElement
        self.marqueeRect = marqueeRect
        self.hiddenElementIDs = hiddenElementIDs
    }

    /// Clears all cached element vertex buffers and CoreText glyph textures.
    public func invalidateCache() {
        elementCache.removeAll()
        textLayoutCache.removeAll()
        textTextureCache.removeAll()
        cacheHitCount = 0
        cacheMissCount = 0
    }

    // MARK: - MTKViewDelegate

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        _ = size
    }

    public func draw(in view: MTKView) {
        render(
            document: document,
            camera: camera,
            selectedIDs: selectedIDs,
            draftElement: draftElement,
            marqueeRect: marqueeRect,
            in: view
        )
    }

    // MARK: - Direct Render APIs

    /// Renders an Excalidraw scene directly into an `MTKView`'s current drawable.
    public func render(
        document: ExcalidrawDocument,
        camera: CanvasCamera,
        selectedIDs: Set<String> = [],
        draftElement: ExcalidrawElement? = nil,
        marqueeRect: CGRect? = nil,
        in view: MTKView
    ) {
        let drawableSize = view.drawableSize
        guard drawableSize.width >= 1, drawableSize.height >= 1 else { return }

        let boundsSize = view.bounds.size
        let viewportSize = (boundsSize.width >= 1 && boundsSize.height >= 1) ? boundsSize : drawableSize
        let pixelScale = max(Float(drawableSize.width / max(viewportSize.width, 1.0)), 1.0)

        ensurePipelines(pixelFormat: view.colorPixelFormat, sampleCount: view.sampleCount)

        guard let passDescriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            return
        }

        let bgRGBA = ColorParser.parseRGBA(document.appState.viewBackgroundColor)
            ?? SIMD4<Float>(1, 1, 1, 1)
        passDescriptor.colorAttachments[0].clearColor = MTLClearColor(
            red: Double(bgRGBA.x),
            green: Double(bgRGBA.y),
            blue: Double(bgRGBA.z),
            alpha: 1.0
        )
        passDescriptor.colorAttachments[0].loadAction = .clear
        passDescriptor.colorAttachments[0].storeAction = .store

        encodeScene(
            document: document,
            camera: camera,
            selectedIDs: selectedIDs,
            draftElement: draftElement,
            marqueeRect: marqueeRect,
            viewportSize: viewportSize,
            pixelScale: pixelScale,
            backgroundRGBA: bgRGBA,
            passDescriptor: passDescriptor,
            commandBuffer: commandBuffer
        )

        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    /// Renders an Excalidraw scene into a newly allocated offscreen `MTLTexture` (synchronous GPU wait).
    /// Useful for GPU-accelerated thumbnails, snapshot verification, and headless macOS rendering tests.
    public func renderToTexture(
        document: ExcalidrawDocument,
        camera: CanvasCamera,
        size: CGSize,
        scale: CGFloat = 2.0,
        selectedIDs: Set<String> = [],
        draftElement: ExcalidrawElement? = nil,
        marqueeRect: CGRect? = nil
    ) -> MTLTexture? {
        let safeScale = max(scale, 1.0)
        let pixelWidth = max(1, Int((size.width * safeScale).rounded()))
        let pixelHeight = max(1, Int((size.height * safeScale).rounded()))

        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: pixelWidth,
            height: pixelHeight,
            mipmapped: false
        )
        texDesc.usage = [.renderTarget, .shaderRead]
        #if os(macOS)
        texDesc.storageMode = device.hasUnifiedMemory ? .shared : .managed
        #else
        texDesc.storageMode = .shared
        #endif

        guard let texture = device.makeTexture(descriptor: texDesc),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            return nil
        }

        ensurePipelines(pixelFormat: .bgra8Unorm, sampleCount: 1)

        let bgRGBA = ColorParser.parseRGBA(document.appState.viewBackgroundColor)
            ?? SIMD4<Float>(1, 1, 1, 1)

        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = texture
        passDesc.colorAttachments[0].clearColor = MTLClearColor(
            red: Double(bgRGBA.x),
            green: Double(bgRGBA.y),
            blue: Double(bgRGBA.z),
            alpha: 1.0
        )
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].storeAction = .store

        encodeScene(
            document: document,
            camera: camera,
            selectedIDs: selectedIDs,
            draftElement: draftElement,
            marqueeRect: marqueeRect,
            viewportSize: size,
            pixelScale: Float(safeScale),
            backgroundRGBA: bgRGBA,
            passDescriptor: passDesc,
            commandBuffer: commandBuffer
        )

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        return texture
    }

    // MARK: - Scene Encoding

    private func encodeScene(
        document: ExcalidrawDocument,
        camera: CanvasCamera,
        selectedIDs: Set<String>,
        draftElement: ExcalidrawElement?,
        marqueeRect: CGRect?,
        viewportSize: CGSize,
        pixelScale: Float,
        backgroundRGBA: SIMD4<Float>,
        passDescriptor: MTLRenderPassDescriptor,
        commandBuffer: MTLCommandBuffer
    ) {
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) else {
            return
        }

        let effectiveGridMode: CanvasGridMode
        if gridMode != .none {
            effectiveGridMode = gridMode
        } else if document.appState.gridModeEnabled == true {
            effectiveGridMode = .dots
        } else {
            effectiveGridMode = .none
        }

        let effectiveSpacing = Float(document.appState.gridSize ?? Int(gridSpacing))
        // Pick subtle contrast grid color depending on dark vs light background luminance.
        let luminance = 0.2126 * backgroundRGBA.x + 0.7152 * backgroundRGBA.y + 0.0722 * backgroundRGBA.z
        let gridColor = luminance < 0.45
            ? SIMD4<Float>(0.85, 0.87, 0.92, 0.22)
            : SIMD4<Float>(0.45, 0.48, 0.54, 0.26)

        var uniforms = CameraUniforms(
            viewportSize: SIMD2<Float>(Float(viewportSize.width), Float(viewportSize.height)),
            scrollX: Float(camera.scrollX),
            scrollY: Float(camera.scrollY),
            zoom: Float(camera.zoom),
            pixelScale: pixelScale,
            gridSpacing: max(effectiveSpacing, 8.0),
            gridMode: effectiveGridMode,
            gridColor: gridColor,
            backgroundColor: backgroundRGBA
        )

        let hasLiveDrag = !activeDragElementIDs.isEmpty
            && (abs(activeDragOffset.x) > 1e-6 || abs(activeDragOffset.y) > 1e-6)
        var dragUniforms = uniforms
        if hasLiveDrag {
            dragUniforms.scrollX += activeDragOffset.x
            dragUniforms.scrollY += activeDragOffset.y
        }

        // 1. Optional dot / line grid pass.
        if effectiveGridMode != .none {
            encoder.setRenderPipelineState(pipelines.grid)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<CameraUniforms>.stride, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }

        // Compute visible scene frustum with generous margin for stroke widths & arrowheads.
        let visibleMargin = CGFloat(64.0 / max(camera.zoom, 0.1))
        let visibleSceneRect = camera.sceneRect(for: viewportSize).insetBy(dx: -visibleMargin, dy: -visibleMargin)
        let draggedVisibleSceneRect = hasLiveDrag
            ? visibleSceneRect.offsetBy(dx: CGFloat(-activeDragOffset.x), dy: CGFloat(-activeDragOffset.y))
            : visibleSceneRect

        let activeElements = document.activeElements
        var elementsByID: [String: ExcalidrawElement] = [:]
        elementsByID.reserveCapacity(activeElements.count)
        var liveIDs: Set<String> = []
        liveIDs.reserveCapacity(activeElements.count)

        for el in activeElements {
            elementsByID[el.id] = transientOverrides[el.id] ?? el
            liveIDs.insert(el.id)
        }

        // Prune GPU vertex & text layout caches for removed/deleted elements.
        if !elementCache.isEmpty {
            elementCache = elementCache.filter { liveIDs.contains($0.key) }
        }
        if !textLayoutCache.isEmpty {
            textLayoutCache = textLayoutCache.filter { liveIDs.contains($0.key) }
        }

        let effectiveTextRasterScale = CGFloat(pixelScale) * CGFloat(max(camera.zoom, 0.5))

        // 2. Render active elements in document z-order.
        for baseElement in activeElements {
            if hiddenElementIDs.contains(baseElement.id) {
                continue
            }

            if let overrideEl = transientOverrides[baseElement.id] {
                switch overrideEl.type {
                case .text:
                    encodeTextElement(
                        overrideEl,
                        elementsByID: elementsByID,
                        visibleRect: visibleSceneRect,
                        rasterScale: effectiveTextRasterScale,
                        backgroundRGBA: backgroundRGBA,
                        useLayoutCache: false,
                        uniforms: &uniforms,
                        encoder: encoder
                    )
                case .image:
                    encodeImageElement(
                        overrideEl,
                        files: document.files,
                        visibleRect: visibleSceneRect,
                        uniforms: &uniforms,
                        encoder: encoder
                    )
                default:
                    let pad = CGFloat(max(overrideEl.strokeWidth * 2.0, 16.0))
                    let bounds = ElementGeometry.rotatedBoundingBox(of: overrideEl).insetBy(dx: -pad, dy: -pad)
                    guard bounds.intersects(visibleSceneRect) else { continue }
                    let mesh = Tessellator.tessellate(element: overrideEl)
                    encodeTransientMesh(mesh, uniforms: &uniforms, encoder: encoder)
                }
                continue
            }

            let isDragged = hasLiveDrag && activeDragElementIDs.contains(baseElement.id)
            let elementVisibleRect = isDragged ? draggedVisibleSceneRect : visibleSceneRect

            switch baseElement.type {
            case .text:
                if isDragged {
                    encodeTextElement(
                        baseElement,
                        elementsByID: elementsByID,
                        visibleRect: elementVisibleRect,
                        rasterScale: effectiveTextRasterScale,
                        backgroundRGBA: backgroundRGBA,
                        useLayoutCache: true,
                        uniforms: &dragUniforms,
                        encoder: encoder
                    )
                } else {
                    encodeTextElement(
                        baseElement,
                        elementsByID: elementsByID,
                        visibleRect: elementVisibleRect,
                        rasterScale: effectiveTextRasterScale,
                        backgroundRGBA: backgroundRGBA,
                        useLayoutCache: true,
                        uniforms: &uniforms,
                        encoder: encoder
                    )
                }

            case .image:
                if isDragged {
                    encodeImageElement(
                        baseElement,
                        files: document.files,
                        visibleRect: elementVisibleRect,
                        uniforms: &dragUniforms,
                        encoder: encoder
                    )
                } else {
                    encodeImageElement(
                        baseElement,
                        files: document.files,
                        visibleRect: elementVisibleRect,
                        uniforms: &uniforms,
                        encoder: encoder
                    )
                }

            default:
                let cached = cachedBuffers(for: baseElement)
                guard cached.bounds.intersects(elementVisibleRect) else { continue }
                if isDragged {
                    encodeCachedBuffers(cached, uniforms: &dragUniforms, encoder: encoder)
                } else {
                    encodeCachedBuffers(cached, uniforms: &uniforms, encoder: encoder)
                }

                if baseElement.type == .frame,
                   let frameName = baseElement.name,
                   !frameName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if isDragged {
                        encodeFrameTitle(
                            frameName,
                            frameElement: baseElement,
                            rasterScale: effectiveTextRasterScale,
                            uniforms: &dragUniforms,
                            encoder: encoder
                        )
                    } else {
                        encodeFrameTitle(
                            frameName,
                            frameElement: baseElement,
                            rasterScale: effectiveTextRasterScale,
                            uniforms: &uniforms,
                            encoder: encoder
                        )
                    }
                }
            }
        }

        // 3. Render in-progress draft preview element (not cached).
        if let draft = draftElement, !draft.isDeleted {
            if draft.type == .text {
                encodeTextElement(
                    draft,
                    elementsByID: elementsByID,
                    visibleRect: visibleSceneRect,
                    rasterScale: effectiveTextRasterScale,
                    backgroundRGBA: backgroundRGBA,
                    useLayoutCache: false,
                    uniforms: &uniforms,
                    encoder: encoder
                )
            } else {
                let mesh = Tessellator.tessellate(element: draft)
                encodeTransientMesh(mesh, uniforms: &uniforms, encoder: encoder)
            }
        }

        // 4. Selection bounding box, 8 resize handles, rotation knob, and drag marquee.
        if !selectedIDs.isEmpty || marqueeRect != nil {
            let selectionSourceElements: [ExcalidrawElement]
            if transientOverrides.isEmpty {
                selectionSourceElements = activeElements
            } else {
                selectionSourceElements = activeElements.map { transientOverrides[$0.id] ?? $0 }
            }

            if hasLiveDrag && !selectedIDs.isEmpty && selectedIDs.allSatisfy({ activeDragElementIDs.contains($0) }) {
                let selectionMesh = Tessellator.tessellateSelection(
                    elements: selectionSourceElements,
                    selectedIDs: selectedIDs,
                    zoom: Float(camera.zoom),
                    marqueeRect: nil
                )
                encodeTransientMesh(selectionMesh, uniforms: &dragUniforms, encoder: encoder)
                if let marqueeRect {
                    let marqueeMesh = Tessellator.tessellateSelection(
                        elements: [],
                        selectedIDs: [],
                        zoom: Float(camera.zoom),
                        marqueeRect: marqueeRect
                    )
                    encodeTransientMesh(marqueeMesh, uniforms: &uniforms, encoder: encoder)
                }
            } else {
                let selectionMesh = Tessellator.tessellateSelection(
                    elements: selectionSourceElements,
                    selectedIDs: selectedIDs,
                    zoom: Float(camera.zoom),
                    marqueeRect: marqueeRect
                )
                encodeTransientMesh(selectionMesh, uniforms: &uniforms, encoder: encoder)
            }
        }

        // 5. Optional Apple Pencil hover cursor ring.
        if let hoverPt = hoverCursorScenePoint {
            let safeZoom = max(Float(camera.zoom), 0.1)
            let radius = max(hoverCursorRadius / safeZoom, 1.5 / safeZoom)
            let ringPts = circlePolyline(
                center: SIMD2<Float>(Float(hoverPt.x), Float(hoverPt.y)),
                radius: radius,
                segments: 20
            )
            let ringVerts = Tessellator.tessellatePolyline(
                ringPts,
                width: 1.5 / safeZoom,
                color: SIMD4<Float>(0.412, 0.396, 0.859, 0.7),
                closed: true
            )
            encodeTransientMesh(TessellatedMesh(strokeVertices: ringVerts), uniforms: &uniforms, encoder: encoder)
        }

        encoder.endEncoding()
    }

    // MARK: - Dirty-Flag Element Buffer Cache

    private func cachedBuffers(for element: ExcalidrawElement) -> CachedElementBuffers {
        let key = ElementCacheKey(
            id: element.id,
            version: element.version,
            versionNonce: element.versionNonce
        )
        if let existing = elementCache[element.id], existing.key == key {
            cacheHitCount += 1
            return existing
        }

        cacheMissCount += 1
        let mesh = Tessellator.tessellate(element: element)
        let pad = CGFloat(max(element.strokeWidth * 2.0, 16.0))
        let bounds = ElementGeometry.rotatedBoundingBox(of: element).insetBy(dx: -pad, dy: -pad)

        let fillBuffer: MTLBuffer? = mesh.fillVertices.isEmpty ? nil : mesh.fillVertices.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return nil }
            return device.makeBuffer(bytes: base, length: ptr.count, options: .storageModeShared)
        }
        let strokeBuffer: MTLBuffer? = mesh.strokeVertices.isEmpty ? nil : mesh.strokeVertices.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return nil }
            return device.makeBuffer(bytes: base, length: ptr.count, options: .storageModeShared)
        }

        let entry = CachedElementBuffers(
            key: key,
            bounds: bounds,
            fillBuffer: fillBuffer,
            fillVertexCount: mesh.fillVertices.count,
            strokeBuffer: strokeBuffer,
            strokeVertexCount: mesh.strokeVertices.count
        )
        elementCache[element.id] = entry
        return entry
    }

    // MARK: - Draw Helpers

    private func encodeCachedBuffers(
        _ cached: CachedElementBuffers,
        uniforms: inout CameraUniforms,
        encoder: MTLRenderCommandEncoder
    ) {
        if let fillBuf = cached.fillBuffer, cached.fillVertexCount > 0 {
            encoder.setRenderPipelineState(pipelines.fill)
            encoder.setVertexBuffer(fillBuf, offset: 0, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<CameraUniforms>.stride, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: cached.fillVertexCount)
        }

        if let strokeBuf = cached.strokeBuffer, cached.strokeVertexCount > 0 {
            encoder.setRenderPipelineState(pipelines.stroke)
            encoder.setVertexBuffer(strokeBuf, offset: 0, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<CameraUniforms>.stride, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: cached.strokeVertexCount)
        }
    }

    private func encodeTransientMesh(
        _ mesh: TessellatedMesh,
        uniforms: inout CameraUniforms,
        encoder: MTLRenderCommandEncoder
    ) {
        if !mesh.fillVertices.isEmpty {
            let byteCount = mesh.fillVertices.count * MemoryLayout<CanvasVertex>.stride
            encoder.setRenderPipelineState(pipelines.fill)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<CameraUniforms>.stride, index: 1)
            if byteCount <= 4096 {
                mesh.fillVertices.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    encoder.setVertexBytes(base, length: byteCount, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: mesh.fillVertices.count)
                }
            } else if let buf = device.makeBuffer(bytes: mesh.fillVertices, length: byteCount, options: .storageModeShared) {
                encoder.setVertexBuffer(buf, offset: 0, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: mesh.fillVertices.count)
            }
        }

        if !mesh.strokeVertices.isEmpty {
            let byteCount = mesh.strokeVertices.count * MemoryLayout<CanvasVertex>.stride
            encoder.setRenderPipelineState(pipelines.stroke)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<CameraUniforms>.stride, index: 1)
            if byteCount <= 4096 {
                mesh.strokeVertices.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    encoder.setVertexBytes(base, length: byteCount, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: mesh.strokeVertices.count)
                }
            } else if let buf = device.makeBuffer(bytes: mesh.strokeVertices, length: byteCount, options: .storageModeShared) {
                encoder.setVertexBuffer(buf, offset: 0, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: mesh.strokeVertices.count)
            }
        }
    }

    private func cachedTextLayout(
        for element: ExcalidrawElement,
        elementsByID: [String: ExcalidrawElement],
        useCache: Bool
    ) -> ResolvedTextLayout? {
        guard useCache else {
            return Tessellator.resolveTextLayout(for: element, elementsByID: elementsByID)
        }
        let container = element.containerId.flatMap { elementsByID[$0] }
        let key = TextLayoutCacheKey(
            version: element.version,
            versionNonce: element.versionNonce,
            containerId: container?.id,
            containerVersion: container?.version ?? 0,
            containerVersionNonce: container?.versionNonce ?? 0
        )
        if let cached = textLayoutCache[element.id], cached.key == key {
            return cached.layout
        }
        let resolved = Tessellator.resolveTextLayout(for: element, elementsByID: elementsByID)
        textLayoutCache[element.id] = CachedTextLayout(key: key, layout: resolved)
        return resolved
    }

    private func encodeTextElement(
        _ element: ExcalidrawElement,
        elementsByID: [String: ExcalidrawElement],
        visibleRect: CGRect,
        rasterScale: CGFloat,
        backgroundRGBA: SIMD4<Float>,
        useLayoutCache: Bool = true,
        uniforms: inout CameraUniforms,
        encoder: MTLRenderCommandEncoder
    ) {
        guard let layout = cachedTextLayout(for: element, elementsByID: elementsByID, useCache: useLayoutCache) else {
            return
        }
        guard layout.contentRect.insetBy(dx: -16, dy: -16).intersects(visibleRect) else {
            return
        }

        guard let cachedTex = textTextureCache.textureForText(
            layout.text,
            fontFamily: layout.fontFamily,
            fontSize: layout.fontSize,
            colorHex: layout.colorHex,
            textAlign: layout.textAlign,
            maxWidth: layout.maxWidth,
            rasterScale: rasterScale
        ) else {
            return
        }

        // Draw subtle background pill behind arrow labels so text remains legible over the stroke.
        if layout.drawsBackgroundPill {
            let pillRect = layout.contentRect.insetBy(dx: -5, dy: -3)
            let pillColor = SIMD4<Float>(backgroundRGBA.x, backgroundRGBA.y, backgroundRGBA.z, 0.92)
            let pillVerts = Tessellator.tessellateFilledRect(pillRect, color: pillColor)
            encodeTransientMesh(TessellatedMesh(fillVertices: pillVerts), uniforms: &uniforms, encoder: encoder)
        }

        // Align the padded CoreText texture quad onto the resolved content rect.
        let texSize = cachedTex.logicalSize
        let quadX: CGFloat
        switch layout.textAlign.lowercased() {
        case "center":
            quadX = layout.contentRect.midX - texSize.width * 0.5
        case "right":
            quadX = layout.contentRect.maxX - texSize.width + 4.0
        default:
            quadX = layout.contentRect.minX - 4.0
        }
        let quadY = layout.contentRect.midY - texSize.height * 0.5
        let quadRect = CGRect(x: quadX, y: quadY, width: texSize.width, height: texSize.height)

        let alpha = Float(min(max(layout.opacity / 100.0, 0.0), 1.0))
        let tint = SIMD4<Float>(1, 1, 1, alpha)
        let verts: [CanvasVertex]
        if abs(layout.angle) > 1e-6 {
            let pivot = SIMD2<Float>(Float(layout.rotationCenter.x), Float(layout.rotationCenter.y))
            let unrotated = Tessellator.tessellateTexturedQuad(rect: quadRect, tintColor: tint, angle: 0)
            verts = unrotated.map { v in
                var copy = v
                copy.position = Tessellator.rotatePoint(v.position, around: pivot, angle: Float(layout.angle))
                return copy
            }
        } else {
            verts = Tessellator.tessellateTexturedQuad(rect: quadRect, tintColor: tint, angle: 0)
        }

        encodeTexturedQuad(verts, texture: cachedTex.texture, uniforms: &uniforms, encoder: encoder)
    }

    private func encodeFrameTitle(
        _ name: String,
        frameElement: ExcalidrawElement,
        rasterScale: CGFloat,
        uniforms: inout CameraUniforms,
        encoder: MTLRenderCommandEncoder
    ) {
        let box = ElementGeometry.boundingBox(of: frameElement)
        guard let cachedTex = textTextureCache.textureForText(
            name,
            fontFamily: 2,
            fontSize: 13.0,
            colorHex: frameElement.strokeColor,
            textAlign: "left",
            maxWidth: nil,
            rasterScale: rasterScale
        ) else {
            return
        }

        let quadRect = CGRect(
            x: box.minX + 2.0,
            y: box.minY - cachedTex.logicalSize.height - 2.0,
            width: cachedTex.logicalSize.width,
            height: cachedTex.logicalSize.height
        )
        let alpha = Float(min(max(frameElement.opacity / 100.0, 0.0), 1.0))
        let verts = Tessellator.tessellateTexturedQuad(
            rect: quadRect,
            tintColor: SIMD4<Float>(1, 1, 1, alpha),
            angle: Float(frameElement.angle)
        )
        encodeTexturedQuad(verts, texture: cachedTex.texture, uniforms: &uniforms, encoder: encoder)
    }

    private func encodeImageElement(
        _ element: ExcalidrawElement,
        files: [String: ExcalidrawBinaryFile],
        visibleRect: CGRect,
        uniforms: inout CameraUniforms,
        encoder: MTLRenderCommandEncoder
    ) {
        let box = ElementGeometry.boundingBox(of: element)
        guard box.intersects(visibleRect),
              let fileId = element.fileId,
              let file = files[fileId],
              let texture = textTextureCache.textureForImage(fileID: fileId, dataURL: file.dataURL) else {
            return
        }

        let alpha = Float(min(max(element.opacity / 100.0, 0.0), 1.0))
        let verts = Tessellator.tessellateTexturedQuad(
            rect: box,
            tintColor: SIMD4<Float>(1, 1, 1, alpha),
            angle: Float(element.angle)
        )
        encodeTexturedQuad(verts, texture: texture, uniforms: &uniforms, encoder: encoder)
    }

    private func encodeTexturedQuad(
        _ vertices: [CanvasVertex],
        texture: MTLTexture,
        uniforms: inout CameraUniforms,
        encoder: MTLRenderCommandEncoder
    ) {
        guard !vertices.isEmpty else { return }
        let byteCount = vertices.count * MemoryLayout<CanvasVertex>.stride
        encoder.setRenderPipelineState(pipelines.textured)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<CameraUniforms>.stride, index: 1)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentSamplerState(samplerState, index: 0)
        vertices.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            encoder.setVertexBytes(base, length: byteCount, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices.count)
        }
    }

    private func circlePolyline(center: SIMD2<Float>, radius: Float, segments: Int) -> [SIMD2<Float>] {
        var pts: [SIMD2<Float>] = []
        pts.reserveCapacity(segments)
        let step = (2.0 * Float.pi) / Float(max(segments, 8))
        for i in 0..<segments {
            let a = Float(i) * step
            pts.append(center + SIMD2<Float>(cos(a) * radius, sin(a) * radius))
        }
        return pts
    }

    // MARK: - Pipeline Construction

    private func ensurePipelines(pixelFormat: MTLPixelFormat, sampleCount: Int) {
        let safeSamples = max(sampleCount, 1)
        if pipelines.pixelFormat == pixelFormat && pipelines.sampleCount == safeSamples {
            return
        }
        if let rebuilt = Self.buildPipelines(
            device: device,
            library: shaderLibrary,
            pixelFormat: pixelFormat,
            sampleCount: safeSamples
        ) {
            pipelines = rebuilt
        }
    }

    private static func buildPipelines(
        device: MTLDevice,
        library: MTLLibrary,
        pixelFormat: MTLPixelFormat,
        sampleCount: Int
    ) -> PipelineBundle? {
        func makePipeline(vertex: String, fragment: String) -> MTLRenderPipelineState? {
            guard let vFn = library.makeFunction(name: vertex),
                  let fFn = library.makeFunction(name: fragment) else {
                return nil
            }
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vFn
            desc.fragmentFunction = fFn
            desc.rasterSampleCount = sampleCount
            if let att = desc.colorAttachments[0] {
                att.pixelFormat = pixelFormat
                att.isBlendingEnabled = true
                att.rgbBlendOperation = .add
                att.alphaBlendOperation = .add
                // Premultiplied alpha blending matches both our geometry shaders and CoreText CGContext textures.
                att.sourceRGBBlendFactor = .one
                att.destinationRGBBlendFactor = .oneMinusSourceAlpha
                att.sourceAlphaBlendFactor = .one
                att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            return try? device.makeRenderPipelineState(descriptor: desc)
        }

        guard let grid = makePipeline(vertex: "gridVertex", fragment: "gridFragment"),
              let fill = makePipeline(vertex: "fillVertex", fragment: "fillFragment"),
              let stroke = makePipeline(vertex: "strokeVertex", fragment: "strokeFragment"),
              let textured = makePipeline(vertex: "texturedVertex", fragment: "texturedFragment") else {
            return nil
        }

        return PipelineBundle(
            pixelFormat: pixelFormat,
            sampleCount: sampleCount,
            grid: grid,
            fill: fill,
            stroke: stroke,
            textured: textured
        )
    }
}
