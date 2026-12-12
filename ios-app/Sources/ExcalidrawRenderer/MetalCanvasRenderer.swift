import CoreGraphics
import ExcalidrawCore
import Foundation
import Metal
import MetalKit
import QuartzCore
import simd
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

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

    private struct ElementCacheKey: Hashable, Equatable {
        let id: String
        let version: Int
        let versionNonce: Int
    }

    private struct CachedElementVertices {
        let key: ElementCacheKey
        let bounds: CGRect
        let vertices: ContiguousArray<CanvasVertex>
    }

    private struct StaticArenaSlice {
        let bounds: CGRect
        let vertexStart: Int
        let vertexCount: Int
    }

    private struct StaticVectorArena {
        let keys: [ElementCacheKey]
        let buffer: MTLBuffer?
        let totalVertices: Int
        let slicesByID: [String: StaticArenaSlice]
    }

    private enum ArenaUniformKind: Equatable {
        case base
        case dragged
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
    public var camera: CanvasCamera = CanvasCamera() {
        didSet {
            if camera != oldValue { requestRedraw() }
        }
    }
    public var selectedIDs: Set<String> = [] {
        didSet {
            if selectedIDs != oldValue { requestRedraw() }
        }
    }
    public var hiddenElementIDs: Set<String> = [] {
        didSet {
            if hiddenElementIDs != oldValue { requestRedraw() }
        }
    }
    /// Element IDs translated purely on the GPU by `activeDragOffset` (zero re-tessellation during drag).
    public var activeDragElementIDs: Set<String> = [] {
        didSet {
            if activeDragElementIDs != oldValue { requestRedraw() }
        }
    }
    /// Live scene-space translation applied on the GPU to `activeDragElementIDs` and their selection box.
    public var activeDragOffset: SIMD2<Float> = .zero {
        didSet {
            if activeDragOffset != oldValue { requestRedraw() }
        }
    }
    /// Live transient element overrides (used for rubber-banding bound arrows, resizing, or rotating at 120Hz).
    public var transientOverrides: [String: ExcalidrawElement] = [:] {
        didSet {
            if !transientOverrides.isEmpty || !oldValue.isEmpty { requestRedraw() }
        }
    }
    public var draftElement: ExcalidrawElement? {
        didSet {
            if draftElement != oldValue { requestRedraw() }
        }
    }
    public var marqueeRect: CGRect? {
        didSet {
            if marqueeRect != oldValue { requestRedraw() }
        }
    }
    public var gridMode: CanvasGridMode = .none {
        didSet {
            if gridMode != oldValue { requestRedraw() }
        }
    }
    public var gridSpacing: Float = 20.0 {
        didSet {
            if gridSpacing != oldValue { requestRedraw() }
        }
    }
    /// Enables web-Excalidraw GPU dark mode (`invert(93%) hue-rotate(180deg)`) on canvas vectors,
    /// text, and background with zero vertex re-tessellation, while keeping embedded images un-inverted.
    public var isDarkMode: Bool = false {
        didSet {
            if isDarkMode != oldValue { requestRedraw() }
        }
    }
    public var hoverCursorScenePoint: CGPoint? {
        didSet {
            if hoverCursorScenePoint != oldValue { requestRedraw() }
        }
    }
    public var hoverCursorRadius: Float = 6.0 {
        didSet {
            if hoverCursorRadius != oldValue { requestRedraw() }
        }
    }
    /// Optional focused vertex handle index when a single `.line` or `.arrow` is selected.
    public var focusedLinearPointIndex: Int? {
        didSet {
            if focusedLinearPointIndex != oldValue { requestRedraw() }
        }
    }
    /// True while drawing a multi-point `.line` / `.arrow` so committed anchor points render as crisp dots.
    public var showDraftLinearHandles: Bool = false {
        didSet {
            if showDraftLinearHandles != oldValue { requestRedraw() }
        }
    }
    /// Transient freehand circle/lasso loop while quoting a region into AI Chat (never mutates scene).
    public var lassoQuotePoints: [CGPoint] = [] {
        didSet {
            if lassoQuotePoints != oldValue { requestRedraw() }
        }
    }
    /// Temporary glowing highlight rect when clicking or hovering an AI quote chip in chat.
    public var highlightedQuoteRect: CGRect? = nil {
        didSet {
            if highlightedQuoteRect != oldValue { requestRedraw() }
        }
    }

    // MARK: - Cache & Render Loop Telemetry (useful for profiling & unit tests)

    public var cachedElementCount: Int { elementCache.count }
    public private(set) var cacheHitCount: Int = 0
    public private(set) var cacheMissCount: Int = 0
    public private(set) var isInteractiveLoopActive: Bool = false
    public private(set) var liveFreedrawVertexCount: Int = 0
    public var staticArenaBufferLength: Int { staticArena?.buffer?.length ?? 0 }

    // MARK: - Private State

    private weak var attachedView: MTKView?
    private var idleSettleWorkItem: DispatchWorkItem?
    private var lastSyncedDocumentRevision: UInt64?
    private var cachedSpatialIndex: SpatialElementIndex?

    private let shaderLibrary: MTLLibrary
    private let samplerState: MTLSamplerState
    private var pipelines: PipelineBundle
    private var elementCache: [String: CachedElementVertices] = [:]
    private var staticArena: StaticVectorArena?
    private var textLayoutCache: [String: CachedTextLayout] = [:]

    // Triple-buffered transient vertex ring (selection chrome, marquee, large draft shapes) -> 0 per-frame allocations.
    private var transientRingBuffers: [MTLBuffer?] = [nil, nil, nil]
    private var transientRingCapacities: [Int] = [0, 0, 0]
    private var transientRingSlot: Int = 0
    private var transientSlotUsedVertices: Int = 0
    private var transientScratchVertices: ContiguousArray<CanvasVertex> = []

    // Double-buffered O(1) incremental live freedraw vertex arena.
    private var liveFreedrawBuffers: [MTLBuffer?] = [nil, nil]
    private var liveFreedrawCapacities: [Int] = [0, 0]
    private var liveFreedrawRingSlot: Int = 0
    private var liveFreedrawLastPoint: SIMD2<Float>?
    private var liveFreedrawLastHalfWidth: Float = 1.5
    private var liveFreedrawColor: SIMD4<Float> = SIMD4<Float>(0.1, 0.1, 0.1, 1.0)
    private var liveFreedrawBaseWidth: Double = 3.6
    private var liveFreedrawRunningPressure: Double = 0.65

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

    // MARK: - MTKView Setup, Demand-Driven Loop & Scene Binding

    /// Configures an `MTKView` for demand-driven rendering when idle (0% idle CPU/GPU)
    /// and 120Hz ProMotion rendering during active gestures, capped to double buffering (`maximumDrawableCount = 2`).
    public func configure(mtkView: MTKView, preferredFramesPerSecond: Int = 120) {
        attachedView = mtkView
        mtkView.device = device
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.depthStencilPixelFormat = .invalid
        mtkView.framebufferOnly = true
        mtkView.preferredFramesPerSecond = preferredFramesPerSecond
        mtkView.enableSetNeedsDisplay = true
        mtkView.isPaused = true
        isInteractiveLoopActive = false
        #if canImport(AppKit)
        mtkView.wantsLayer = true
        #endif
        if let metalLayer = mtkView.layer as? CAMetalLayer {
            metalLayer.maximumDrawableCount = 2
        }
        mtkView.delegate = self
        ensurePipelines(pixelFormat: mtkView.colorPixelFormat, sampleCount: mtkView.sampleCount)
        requestRedraw()
    }

    /// Marks the attached `MTKView` dirty so a single frame renders on the next display cycle when paused.
    public func requestRedraw() {
        guard let view = attachedView, view.isPaused else { return }
        #if canImport(UIKit)
        view.setNeedsDisplay()
        #elseif canImport(AppKit)
        view.needsDisplay = true
        #endif
    }

    /// Promotes the attached `MTKView` to continuous 120Hz ProMotion rendering during active gestures,
    /// or returns it to paused demand-driven mode (`0%` idle CPU) once interaction finishes.
    public func setInteractiveRendering(_ active: Bool, settleAfter: TimeInterval = 0) {
        idleSettleWorkItem?.cancel()
        idleSettleWorkItem = nil

        guard let view = attachedView else {
            isInteractiveLoopActive = active && settleAfter <= 0
            return
        }

        if active {
            if view.isPaused || view.enableSetNeedsDisplay {
                view.enableSetNeedsDisplay = false
                view.isPaused = false
            }
            isInteractiveLoopActive = true
            if settleAfter > 0 {
                let work = DispatchWorkItem { [weak self] in
                    self?.pauseInteractiveLoop()
                }
                idleSettleWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + settleAfter, execute: work)
            }
        } else {
            pauseInteractiveLoop()
        }
    }

    private func pauseInteractiveLoop() {
        idleSettleWorkItem?.cancel()
        idleSettleWorkItem = nil
        isInteractiveLoopActive = false
        guard let view = attachedView else { return }
        if !view.isPaused || !view.enableSetNeedsDisplay {
            view.enableSetNeedsDisplay = true
            view.isPaused = true
        }
        requestRedraw()
    }

    /// Atomically updates all scene properties consumed on the next `MTKViewDelegate` frame.
    public func updateScene(
        document: ExcalidrawDocument,
        camera: CanvasCamera,
        selectedIDs: Set<String> = [],
        draftElement: ExcalidrawElement? = nil,
        marqueeRect: CGRect? = nil,
        hiddenElementIDs: Set<String> = [],
        spatialIndex: SpatialElementIndex? = nil,
        documentRevision: UInt64? = nil
    ) {
        let docChanged: Bool
        if let documentRevision {
            docChanged = (lastSyncedDocumentRevision != documentRevision)
            lastSyncedDocumentRevision = documentRevision
        } else {
            docChanged = true
            lastSyncedDocumentRevision = nil
        }

        let needsFrame = docChanged
            || self.camera != camera
            || self.selectedIDs != selectedIDs
            || self.draftElement != draftElement
            || self.marqueeRect != marqueeRect
            || self.hiddenElementIDs != hiddenElementIDs

        self.document = document
        self.cachedSpatialIndex = spatialIndex
        self.camera = camera
        self.selectedIDs = selectedIDs
        self.draftElement = draftElement
        self.marqueeRect = marqueeRect
        self.hiddenElementIDs = hiddenElementIDs

        if needsFrame {
            requestRedraw()
        }
    }

    /// Clears all cached element vertices, batched Metal arenas, and CoreText glyph textures.
    public func invalidateCache() {
        elementCache.removeAll()
        staticArena = nil
        textLayoutCache.removeAll()
        textTextureCache.removeAll()
        transientRingBuffers = [nil, nil, nil]
        transientRingCapacities = [0, 0, 0]
        transientSlotUsedVertices = 0
        cacheHitCount = 0
        cacheMissCount = 0
        requestRedraw()
    }

    /// Releases all recreatable GPU buffers and textures when the window is miniaturized, hidden, or backgrounded.
    public func purgeVolatileMemory() {
        pauseInteractiveLoop()
        staticArena = nil
        elementCache.removeAll(keepingCapacity: false)
        textLayoutCache.removeAll(keepingCapacity: false)
        textTextureCache.removeAll()
        transientRingBuffers = [nil, nil, nil]
        transientRingCapacities = [0, 0, 0]
        transientSlotUsedVertices = 0
        transientScratchVertices.removeAll(keepingCapacity: false)
        liveFreedrawBuffers = [nil, nil]
        liveFreedrawCapacities = [0, 0]
        liveFreedrawVertexCount = 0
        liveFreedrawLastPoint = nil
    }

    // MARK: - O(1) Incremental Live Freedraw API

    /// Begins an incremental GPU-backed freedraw stroke, tessellating only the initial point cap.
    public func beginLiveFreedraw(
        at point: CGPoint,
        pressure: Double = 0.5,
        strokeColorHex: String,
        strokeWidth: Double,
        opacity: Double = 100.0,
        simulatePressure: Bool = true
    ) {
        liveFreedrawRingSlot = (liveFreedrawRingSlot + 1) & 1
        liveFreedrawVertexCount = 0

        let rgba = ColorParser.parseRGBA(strokeColorHex, opacityPercent: opacity)
        liveFreedrawColor = rgba
        let baseWidth = max(1.0, strokeWidth * 1.8)
        liveFreedrawBaseWidth = baseWidth
        let clampedP = simulatePressure ? 0.65 : min(max(pressure, 0.0), 1.0)
        liveFreedrawRunningPressure = clampedP
        let initialWidth = max(0.75, baseWidth * (0.35 + 0.9 * clampedP) * 0.65)
        let hw = Float(initialWidth * 0.5)
        let p0 = SIMD2<Float>(Float(point.x), Float(point.y))
        liveFreedrawLastPoint = p0
        liveFreedrawLastHalfWidth = hw

        guard rgba.w > 0.0001 else { return }
        let dotVerts = Tessellator.tessellateIncrementalFreedrawSegment(
            from: p0,
            to: p0,
            startHalfWidth: hw,
            endHalfWidth: hw,
            color: rgba,
            includeStartCap: true
        )
        appendVerticesToLiveFreedrawBuffer(dotVerts)
        requestRedraw()
    }

    /// Appends a single pointer/stylus sample in `O(1)` time without re-tessellating earlier stroke segments.
    public func appendLiveFreedrawPoint(
        _ point: CGPoint,
        pressure: Double = 0.5,
        simulatePressure: Bool = true
    ) {
        guard liveFreedrawColor.w > 0.0001, let p0 = liveFreedrawLastPoint else { return }
        let p1 = SIMD2<Float>(Float(point.x), Float(point.y))
        let dist = Double(simd_distance(p0, p1))
        guard dist >= 0.2 else { return }

        let effectiveP: Double
        if simulatePressure {
            let speedFactor = min(dist / 24.0, 1.0)
            let targetP = 0.85 - speedFactor * 0.5
            liveFreedrawRunningPressure = liveFreedrawRunningPressure * 0.65 + targetP * 0.35
            effectiveP = liveFreedrawRunningPressure
        } else {
            effectiveP = min(max(pressure, 0.0), 1.0)
        }

        let width = max(0.75, liveFreedrawBaseWidth * (0.35 + 0.9 * effectiveP))
        let hw1 = Float(width * 0.5)
        let segVerts = Tessellator.tessellateIncrementalFreedrawSegment(
            from: p0,
            to: p1,
            startHalfWidth: liveFreedrawLastHalfWidth,
            endHalfWidth: hw1,
            color: liveFreedrawColor,
            includeStartCap: false
        )
        liveFreedrawLastPoint = p1
        liveFreedrawLastHalfWidth = hw1
        appendVerticesToLiveFreedrawBuffer(segVerts)
        requestRedraw()
    }

    /// Clears the temporary live freedraw GPU ribbon once the finalized stroke is committed to `SceneStore`.
    public func clearLiveFreedraw() {
        let hadVertices = liveFreedrawVertexCount > 0
        liveFreedrawVertexCount = 0
        liveFreedrawLastPoint = nil
        if hadVertices {
            requestRedraw()
        }
    }

    private func appendVerticesToLiveFreedrawBuffer(_ newVertices: [CanvasVertex]) {
        guard !newVertices.isEmpty else { return }
        let slot = liveFreedrawRingSlot
        let needed = liveFreedrawVertexCount + newVertices.count
        let stride = MemoryLayout<CanvasVertex>.stride

        if liveFreedrawBuffers[slot] == nil || needed > liveFreedrawCapacities[slot] {
            let newCap = max(max(liveFreedrawCapacities[slot] * 2, 4096), needed)
            guard let newBuf = device.makeBuffer(length: newCap * stride, options: .storageModeShared) else {
                return
            }
            if liveFreedrawVertexCount > 0, let oldBuf = liveFreedrawBuffers[slot] {
                memcpy(newBuf.contents(), oldBuf.contents(), liveFreedrawVertexCount * stride)
            }
            liveFreedrawBuffers[slot] = newBuf
            liveFreedrawCapacities[slot] = newCap
        }

        guard let buf = liveFreedrawBuffers[slot] else { return }
        newVertices.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            memcpy(buf.contents().advanced(by: liveFreedrawVertexCount * stride), base, raw.count)
        }
        liveFreedrawVertexCount = needed
    }

    // MARK: - MTKViewDelegate

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        _ = size
        if let metalLayer = view.layer as? CAMetalLayer, metalLayer.maximumDrawableCount != 2 {
            metalLayer.maximumDrawableCount = 2
        }
        requestRedraw()
    }

    public func draw(in view: MTKView) {
        if let metalLayer = view.layer as? CAMetalLayer, metalLayer.maximumDrawableCount != 2 {
            metalLayer.maximumDrawableCount = 2
        }
        render(
            document: document,
            camera: camera,
            selectedIDs: selectedIDs,
            draftElement: draftElement,
            marqueeRect: marqueeRect,
            in: view,
            precomputedIndex: cachedSpatialIndex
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
        in view: MTKView,
        precomputedIndex: SpatialElementIndex? = nil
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

        let rawBgRGBA = ColorParser.parseRGBA(document.appState.viewBackgroundColor)
            ?? SIMD4<Float>(1, 1, 1, 1)
        let effectiveBgRGBA = isDarkMode ? ColorParser.applyDarkMode(rawBgRGBA) : rawBgRGBA
        passDescriptor.colorAttachments[0].clearColor = MTLClearColor(
            red: Double(effectiveBgRGBA.x),
            green: Double(effectiveBgRGBA.y),
            blue: Double(effectiveBgRGBA.z),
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
            rawBackgroundRGBA: rawBgRGBA,
            effectiveBackgroundRGBA: effectiveBgRGBA,
            passDescriptor: passDescriptor,
            commandBuffer: commandBuffer,
            precomputedIndex: precomputedIndex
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

        let rawBgRGBA = ColorParser.parseRGBA(document.appState.viewBackgroundColor)
            ?? SIMD4<Float>(1, 1, 1, 1)
        let effectiveBgRGBA = isDarkMode ? ColorParser.applyDarkMode(rawBgRGBA) : rawBgRGBA

        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = texture
        passDesc.colorAttachments[0].clearColor = MTLClearColor(
            red: Double(effectiveBgRGBA.x),
            green: Double(effectiveBgRGBA.y),
            blue: Double(effectiveBgRGBA.z),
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
            rawBackgroundRGBA: rawBgRGBA,
            effectiveBackgroundRGBA: effectiveBgRGBA,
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
        rawBackgroundRGBA: SIMD4<Float>,
        effectiveBackgroundRGBA: SIMD4<Float>,
        passDescriptor: MTLRenderPassDescriptor,
        commandBuffer: MTLCommandBuffer,
        precomputedIndex: SpatialElementIndex? = nil
    ) {
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) else {
            return
        }

        transientRingSlot = (transientRingSlot + 1) % 3
        transientSlotUsedVertices = 0

        let effectiveGridMode: CanvasGridMode
        if gridMode != .none {
            effectiveGridMode = gridMode
        } else if document.appState.gridModeEnabled == true {
            effectiveGridMode = .dots
        } else {
            effectiveGridMode = .none
        }

        let effectiveSpacing = Float(document.appState.gridSize ?? Int(gridSpacing))
        // Pick subtle contrast grid color depending on effective dark vs light background luminance.
        let luminance = 0.2126 * effectiveBackgroundRGBA.x + 0.7152 * effectiveBackgroundRGBA.y + 0.0722 * effectiveBackgroundRGBA.z
        let gridColor = luminance < 0.45
            ? SIMD4<Float>(0.85, 0.87, 0.92, 0.24)
            : SIMD4<Float>(0.45, 0.48, 0.54, 0.26)

        var uniforms = CameraUniforms(
            viewportSize: SIMD2<Float>(Float(viewportSize.width), Float(viewportSize.height)),
            scrollX: Float(camera.scrollX),
            scrollY: Float(camera.scrollY),
            zoom: Float(camera.zoom),
            pixelScale: pixelScale,
            gridSpacing: max(effectiveSpacing, 8.0),
            gridMode: effectiveGridMode,
            darkMode: isDarkMode,
            gridColor: gridColor,
            backgroundColor: effectiveBackgroundRGBA
        )

        // Selection handles, marquee, draft dots, and hover cursor stay crisp without dark-mode inversion.
        var overlayUniforms = uniforms
        overlayUniforms.gridMode &= ~CameraUniforms.darkModeBit

        let hasLiveDrag = !activeDragElementIDs.isEmpty
            && (abs(activeDragOffset.x) > 1e-6 || abs(activeDragOffset.y) > 1e-6)
        var dragUniforms = uniforms
        var dragOverlayUniforms = overlayUniforms
        if hasLiveDrag {
            dragUniforms.scrollX += activeDragOffset.x
            dragUniforms.scrollY += activeDragOffset.y
            dragOverlayUniforms.scrollX += activeDragOffset.x
            dragOverlayUniforms.scrollY += activeDragOffset.y
        }
        let backgroundRGBA = rawBackgroundRGBA
        let selectionAccent = isDarkMode
            ? SIMD4<Float>(0.545, 0.529, 0.961, 1.0)
            : SIMD4<Float>(0.412, 0.396, 0.859, 1.0)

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

        let activeElements: [ExcalidrawElement]
        let baseElementsByID: [String: ExcalidrawElement]
        if let precomputedIndex {
            activeElements = precomputedIndex.activeElements
            baseElementsByID = precomputedIndex.elementsByID
        } else {
            let active = document.activeElements
            activeElements = active
            var dict: [String: ExcalidrawElement] = [:]
            dict.reserveCapacity(active.count)
            for el in active {
                dict[el.id] = el
            }
            baseElementsByID = dict
        }

        let elementsByID: [String: ExcalidrawElement]
        if transientOverrides.isEmpty {
            elementsByID = baseElementsByID
        } else {
            var merged = baseElementsByID
            for (k, v) in transientOverrides where baseElementsByID[k] != nil {
                merged[k] = v
            }
            elementsByID = merged
        }

        // Prune GPU vertex & text layout caches ONLY when removed/deleted keys actually exist.
        if elementCache.keys.contains(where: { baseElementsByID[$0] == nil }) {
            elementCache = elementCache.filter { baseElementsByID[$0.key] != nil }
        }
        if textLayoutCache.keys.contains(where: { baseElementsByID[$0] == nil }) {
            textLayoutCache = textLayoutCache.filter { baseElementsByID[$0.key] != nil }
        }

        // Prepare unified static vector arena (reused with 0 allocations across pan/zoom/drag/hover/ink frames).
        let arena = prepareStaticVectorArena(activeElements: activeElements)
        let arenaBuffer = arena.buffer

        var pendingRunKind: ArenaUniformKind?
        var pendingRunStart: Int = 0
        var pendingRunCount: Int = 0

        func flushPendingArenaRun() {
            guard let kind = pendingRunKind, pendingRunCount > 0, let arenaBuffer else {
                pendingRunKind = nil
                pendingRunCount = 0
                return
            }
            encoder.setRenderPipelineState(pipelines.stroke)
            encoder.setVertexBuffer(arenaBuffer, offset: 0, index: 0)
            switch kind {
            case .base:
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<CameraUniforms>.stride, index: 1)
            case .dragged:
                encoder.setVertexBytes(&dragUniforms, length: MemoryLayout<CameraUniforms>.stride, index: 1)
            }
            encoder.drawPrimitives(type: .triangle, vertexStart: pendingRunStart, vertexCount: pendingRunCount)
            pendingRunKind = nil
            pendingRunCount = 0
        }

        func appendArenaSlice(start: Int, count: Int, kind: ArenaUniformKind) {
            guard count > 0 else { return }
            if pendingRunKind == kind && (pendingRunStart + pendingRunCount) == start {
                pendingRunCount += count
            } else {
                flushPendingArenaRun()
                pendingRunKind = kind
                pendingRunStart = start
                pendingRunCount = count
            }
        }

        let effectiveTextRasterScale = CGFloat(pixelScale) * CGFloat(max(camera.zoom, 0.5))

        // 2. Render active elements in exact document painter's z-order, coalescing contiguous vector runs.
        for baseElement in activeElements {
            if hiddenElementIDs.contains(baseElement.id) {
                continue
            }

            if let overrideEl = transientOverrides[baseElement.id] {
                flushPendingArenaRun()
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
                flushPendingArenaRun()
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
                flushPendingArenaRun()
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
                if let slice = arena.slicesByID[baseElement.id],
                   slice.bounds.intersects(elementVisibleRect) {
                    appendArenaSlice(
                        start: slice.vertexStart,
                        count: slice.vertexCount,
                        kind: isDragged ? .dragged : .base
                    )
                }

                if baseElement.type == .frame,
                   let frameName = baseElement.name,
                   !frameName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let slice = arena.slicesByID[baseElement.id],
                   slice.bounds.intersects(elementVisibleRect) {
                    flushPendingArenaRun()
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
        flushPendingArenaRun()

        // 3a. Render O(1) incremental live freedraw ink ribbon if active.
        if liveFreedrawVertexCount > 0,
           let liveBuf = liveFreedrawBuffers[liveFreedrawRingSlot] {
            encoder.setRenderPipelineState(pipelines.stroke)
            encoder.setVertexBuffer(liveBuf, offset: 0, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<CameraUniforms>.stride, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: liveFreedrawVertexCount)
        }

        // 3b. Render in-progress draft preview element (not cached).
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
                if showDraftLinearHandles && (draft.type == .line || draft.type == .arrow) {
                    let handleMesh = Tessellator.tessellateLinearDraftHandles(
                        element: draft,
                        zoom: Float(camera.zoom),
                        accentColor: selectionAccent
                    )
                    encodeTransientMesh(handleMesh, uniforms: &overlayUniforms, encoder: encoder)
                }
            }
        }

        // 4. Selection bounding box, 8 resize handles, rotation knob, linear point handles, and drag marquee.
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
                    marqueeRect: nil,
                    focusedLinearPointIndex: focusedLinearPointIndex,
                    accentColor: selectionAccent
                )
                encodeTransientMesh(selectionMesh, uniforms: &dragOverlayUniforms, encoder: encoder)
                if let marqueeRect {
                    let marqueeMesh = Tessellator.tessellateSelection(
                        elements: [],
                        selectedIDs: [],
                        zoom: Float(camera.zoom),
                        marqueeRect: marqueeRect,
                        accentColor: selectionAccent
                    )
                    encodeTransientMesh(marqueeMesh, uniforms: &overlayUniforms, encoder: encoder)
                }
            } else {
                let selectionMesh = Tessellator.tessellateSelection(
                    elements: selectionSourceElements,
                    selectedIDs: selectedIDs,
                    zoom: Float(camera.zoom),
                    marqueeRect: marqueeRect,
                    focusedLinearPointIndex: focusedLinearPointIndex,
                    accentColor: selectionAccent
                )
                encodeTransientMesh(selectionMesh, uniforms: &overlayUniforms, encoder: encoder)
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
                color: SIMD4<Float>(selectionAccent.x, selectionAccent.y, selectionAccent.z, 0.7),
                closed: true
            )
            encodeTransientMesh(TessellatedMesh(strokeVertices: ringVerts), uniforms: &overlayUniforms, encoder: encoder)
        }

        // 6. Optional AI Chat quoted-region highlight pulse & live Circle-to-Quote lasso overlay.
        if let quoteRect = highlightedQuoteRect, !quoteRect.isNull, !quoteRect.isEmpty {
            let safeZoom = max(Float(camera.zoom), 0.1)
            let highlightAccent = SIMD4<Float>(0.42, 0.36, 0.96, 1.0)
            let paddedRect = quoteRect.insetBy(dx: -8.0 / CGFloat(safeZoom), dy: -8.0 / CGFloat(safeZoom))
            let highlightMesh = Tessellator.tessellateSelection(
                elements: [],
                selectedIDs: [],
                zoom: safeZoom,
                marqueeRect: paddedRect,
                accentColor: highlightAccent
            )
            encodeTransientMesh(highlightMesh, uniforms: &overlayUniforms, encoder: encoder)
        }

        if lassoQuotePoints.count >= 2 {
            let safeZoom = max(Float(camera.zoom), 0.1)
            let pts = lassoQuotePoints.map { SIMD2<Float>(Float($0.x), Float($0.y)) }
            let haloVerts = Tessellator.tessellatePolyline(
                pts,
                width: 6.5 / safeZoom,
                color: SIMD4<Float>(0.42, 0.36, 0.96, 0.22),
                closed: false
            )
            let coreVerts = Tessellator.tessellatePolyline(
                pts,
                width: 2.2 / safeZoom,
                color: SIMD4<Float>(0.42, 0.36, 0.96, 0.95),
                closed: false
            )
            var closingVerts: [CanvasVertex] = []
            if let first = pts.first, let last = pts.last, pts.count >= 3 {
                closingVerts = Tessellator.tessellatePolyline(
                    [last, first],
                    width: 1.4 / safeZoom,
                    color: SIMD4<Float>(0.42, 0.36, 0.96, 0.42),
                    closed: false
                )
            }
            let combined = haloVerts + coreVerts + closingVerts
            encodeTransientMesh(TessellatedMesh(strokeVertices: combined), uniforms: &overlayUniforms, encoder: encoder)
        }

        encoder.endEncoding()
    }

    // MARK: - Dirty-Flag Element Vertex Cache & Unified Static Arena

    private func cachedVertices(for element: ExcalidrawElement) -> CachedElementVertices {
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

        var combined = ContiguousArray<CanvasVertex>()
        combined.reserveCapacity(mesh.fillVertices.count + mesh.strokeVertices.count)
        combined.append(contentsOf: mesh.fillVertices)
        combined.append(contentsOf: mesh.strokeVertices)

        let entry = CachedElementVertices(
            key: key,
            bounds: bounds,
            vertices: combined
        )
        elementCache[element.id] = entry
        return entry
    }

    private func prepareStaticVectorArena(activeElements: [ExcalidrawElement]) -> StaticVectorArena {
        var keys: [ElementCacheKey] = []
        keys.reserveCapacity(activeElements.count)
        var resolved: [(id: String, cached: CachedElementVertices)] = []
        resolved.reserveCapacity(activeElements.count)

        for el in activeElements {
            if hiddenElementIDs.contains(el.id) || transientOverrides[el.id] != nil {
                continue
            }
            if el.type == .text || el.type == .image {
                continue
            }
            let cached = cachedVertices(for: el)
            keys.append(cached.key)
            resolved.append((el.id, cached))
        }

        if let existing = staticArena, existing.keys == keys {
            return existing
        }

        let totalVerts = resolved.reduce(0) { $0 + $1.cached.vertices.count }
        guard totalVerts > 0 else {
            let emptyArena = StaticVectorArena(keys: keys, buffer: nil, totalVertices: 0, slicesByID: [:])
            staticArena = emptyArena
            return emptyArena
        }

        let stride = MemoryLayout<CanvasVertex>.stride
        guard let arenaBuf = device.makeBuffer(length: totalVerts * stride, options: .storageModeShared) else {
            let fallback = StaticVectorArena(keys: keys, buffer: nil, totalVertices: 0, slicesByID: [:])
            staticArena = fallback
            return fallback
        }

        var slices: [String: StaticArenaSlice] = [:]
        slices.reserveCapacity(resolved.count)
        let dstBase = arenaBuf.contents()
        var cursor = 0

        for (id, cached) in resolved {
            let count = cached.vertices.count
            if count > 0 {
                cached.vertices.withUnsafeBytes { raw in
                    guard let src = raw.baseAddress else { return }
                    memcpy(dstBase.advanced(by: cursor * stride), src, raw.count)
                }
            }
            slices[id] = StaticArenaSlice(bounds: cached.bounds, vertexStart: cursor, vertexCount: count)
            cursor += count
        }

        let built = StaticVectorArena(
            keys: keys,
            buffer: arenaBuf,
            totalVertices: totalVerts,
            slicesByID: slices
        )
        staticArena = built
        return built
    }

    // MARK: - Draw Helpers

    private func encodeTransientMesh(
        _ mesh: TessellatedMesh,
        uniforms: inout CameraUniforms,
        encoder: MTLRenderCommandEncoder
    ) {
        let fillCount = mesh.fillVertices.count
        let strokeCount = mesh.strokeVertices.count
        let totalCount = fillCount + strokeCount
        guard totalCount > 0 else { return }

        let stride = MemoryLayout<CanvasVertex>.stride
        let byteCount = totalCount * stride

        // `pipelines.stroke` handles both Flags.fill (0) and Flags.strokeRibbon/roundCap (1, 2) identically,
        // allowing a single pipeline bind and draw call per transient mesh.
        encoder.setRenderPipelineState(pipelines.stroke)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<CameraUniforms>.stride, index: 1)

        if byteCount <= 4096 {
            if fillCount == 0 {
                mesh.strokeVertices.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    encoder.setVertexBytes(base, length: byteCount, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: strokeCount)
                }
            } else if strokeCount == 0 {
                mesh.fillVertices.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    encoder.setVertexBytes(base, length: byteCount, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: fillCount)
                }
            } else {
                transientScratchVertices.removeAll(keepingCapacity: true)
                transientScratchVertices.reserveCapacity(totalCount)
                transientScratchVertices.append(contentsOf: mesh.fillVertices)
                transientScratchVertices.append(contentsOf: mesh.strokeVertices)
                transientScratchVertices.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    encoder.setVertexBytes(base, length: byteCount, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: totalCount)
                }
            }
            return
        }

        let slot = transientRingSlot
        if transientRingBuffers[slot] == nil || (transientSlotUsedVertices + totalCount) > transientRingCapacities[slot] {
            let newCap = max(max(transientRingCapacities[slot] * 2, 1024), totalCount)
            guard let newBuf = device.makeBuffer(length: newCap * stride, options: .storageModeShared) else {
                return
            }
            transientRingBuffers[slot] = newBuf
            transientRingCapacities[slot] = newCap
            transientSlotUsedVertices = 0
        }

        guard let ringBuf = transientRingBuffers[slot] else { return }
        let startVertex = transientSlotUsedVertices
        var writePtr = ringBuf.contents().advanced(by: startVertex * stride)
        if fillCount > 0 {
            mesh.fillVertices.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                memcpy(writePtr, base, raw.count)
                writePtr = writePtr.advanced(by: raw.count)
            }
        }
        if strokeCount > 0 {
            mesh.strokeVertices.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                memcpy(writePtr, base, raw.count)
            }
        }
        transientSlotUsedVertices = startVertex + totalCount

        encoder.setVertexBuffer(ringBuf, offset: 0, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: startVertex, vertexCount: totalCount)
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

        let tint = ColorParser.parseRGBA(layout.colorHex, opacityPercent: layout.opacity)
        guard tint.w > 0.0001 else { return }
        let verts: [CanvasVertex]
        if abs(layout.angle) > 1e-6 {
            let pivot = SIMD2<Float>(Float(layout.rotationCenter.x), Float(layout.rotationCenter.y))
            let unrotated = Tessellator.tessellateTexturedQuad(
                rect: quadRect,
                tintColor: tint,
                angle: 0,
                flags: .alphaMaskQuad
            )
            verts = unrotated.map { v in
                var copy = v
                copy.position = Tessellator.rotatePoint(v.position, around: pivot, angle: Float(layout.angle))
                return copy
            }
        } else {
            verts = Tessellator.tessellateTexturedQuad(
                rect: quadRect,
                tintColor: tint,
                angle: 0,
                flags: .alphaMaskQuad
            )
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
        let tint = ColorParser.parseRGBA(frameElement.strokeColor, opacityPercent: frameElement.opacity)
        guard tint.w > 0.0001 else { return }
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
        let verts = Tessellator.tessellateTexturedQuad(
            rect: quadRect,
            tintColor: tint,
            angle: Float(frameElement.angle),
            flags: .alphaMaskQuad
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
