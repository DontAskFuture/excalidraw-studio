import CoreGraphics
import ExcalidrawCore
import ExcalidrawRenderer
import Foundation
import MetalKit
import SwiftUI
import simd

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Shared Canvas Interaction Controller (Cross-Platform)

/// Coordinates pointer/Apple Pencil drag-to-create shapes, selection/move/resize/rotate handles,
/// marquee box selection, arrow shape-binding, erasing, and hover preview for both UIKit (iOS/iPadOS)
/// and AppKit (macOS).
@MainActor
final class CanvasInteractionController {
    private enum Mode {
        case idle
        case panning(lastViewPoint: CGPoint)
        case draggingSelection(
            startScenePoint: CGPoint,
            currentDelta: CGSize,
            draggedIDs: Set<String>,
            partialArrowIDs: Set<String>
        )
        case draggingLinearPoint(
            elementID: String,
            pointIndex: Int,
            originalElement: ExcalidrawElement,
            initialPoints: [CGPoint],
            currentPoints: [CGPoint],
            insertedNewPoint: Bool,
            roundnessOverride: Roundness??,
            startBindingOverride: ElementBinding??,
            endBindingOverride: ElementBinding??
        )
        case resizing(elementID: String, handle: SelectionHandleKind, initialBounds: CGRect, currentBounds: CGRect)
        case rotating(elementID: String, center: CGPoint, startPointerAngle: Double, initialElementAngle: Double, currentAngle: Double)
        case creatingShape(tool: ToolType, startScenePoint: CGPoint, startBindingID: String?)
        case creatingMultiPointLinear(
            tool: ToolType,
            points: [CGPoint],
            hoverPoint: CGPoint,
            startBindingID: String?
        )
        case marquee(startScenePoint: CGPoint)
        case erasing
        case drawingFreehand(points: [FreehandPoint])
        case lassoQuoting(points: [CGPoint])
    }

    unowned let sceneStore: SceneStore
    weak var renderer: MetalCanvasRenderer?
    var isInlineTextEditing: Bool = false
    var isAIChatEnabled: Bool = false
    var isLassoQuoteActive: Bool = false
    var highlightedQuoteRect: CGRect? = nil
    var onRequestTextEdit: ((CGPoint, ExcalidrawElement?) -> Void)?
    var onPencilDoubleTap: (() -> Void)?
    var onCopySelection: (() -> Void)?
    var onCutSelection: (() -> Void)?
    var onPasteClipboard: ((CGPoint?) -> Void)?
    var canPasteClipboard: (() -> Bool)?
    var onLassoQuoteCompleted: (([CGPoint]) -> Void)?
    var onLassoQuoteCancelled: (() -> Void)?
    var onQuoteSelectionInAI: (() -> Void)?
    var onStartLassoQuoteMode: (() -> Void)?

    private(set) var lastHoverScenePoint: CGPoint?
    private var lastHoverAtCopy: CGPoint?

    private var mode: Mode = .idle
    private var draftElement: ExcalidrawElement?
    private var marqueeRect: CGRect?
    private var hiddenElementIDs: Set<String> = []
    private var activeDragElementIDs: Set<String> = []
    private var activeDragOffset: SIMD2<Float> = .zero
    private var transientOverrides: [String: ExcalidrawElement] = [:]
    private var focusedLinearPointIndex: Int?

    #if os(macOS)
    /// On macOS the system hardware `NSCursor` already tracks the pointer at zero latency;
    /// drawing a second Metal hover ring adds frame lag, extra GPU redraws, and can stick over HUD overlays.
    var showsMetalHoverCursor: Bool = false
    #else
    var showsMetalHoverCursor: Bool = true
    #endif

    var hasActiveMetalHoverCursor: Bool {
        renderer?.hoverCursorScenePoint != nil
    }

    var isCreatingMultiPointLinear: Bool {
        if case .creatingMultiPointLinear = mode { return true }
        return false
    }

    /// High-frequency camera updated directly on the Metal renderer during pan/zoom without
    /// triggering 120Hz SwiftUI view-tree re-evaluations.
    private(set) var liveCamera: CanvasCamera
    private var lastSyncedStoreCamera: CanvasCamera
    private var cameraFlushWorkItem: DispatchWorkItem?

    init(sceneStore: SceneStore, renderer: MetalCanvasRenderer?) {
        self.sceneStore = sceneStore
        self.renderer = renderer
        self.liveCamera = sceneStore.camera
        self.lastSyncedStoreCamera = sceneStore.camera
    }

    func syncRendererState(gridMode: CanvasGridMode, isDarkMode: Bool = false, hiddenElementIDs: Set<String> = []) {
        self.hiddenElementIDs = hiddenElementIDs
        if case .creatingMultiPointLinear(let tool, _, _, _) = mode, sceneStore.activeTool != tool {
            finishMultiPointLinear(commitTrailingPoint: nil, switchToSelect: false)
        }
        if sceneStore.selectedElementIDs.count != 1 {
            focusedLinearPointIndex = nil
        } else if let idx = focusedLinearPointIndex,
                  let single = sceneStore.selectedElements.first,
                  ((single.type != .line && single.type != .arrow) || idx >= (single.packedPoints?.count ?? 0)) {
            focusedLinearPointIndex = nil
        }
        if sceneStore.camera != lastSyncedStoreCamera {
            cameraFlushWorkItem?.cancel()
            liveCamera = sceneStore.camera
            lastSyncedStoreCamera = sceneStore.camera
        }
        renderer?.gridMode = gridMode
        renderer?.isDarkMode = isDarkMode
        renderer?.activeDragElementIDs = activeDragElementIDs
        renderer?.activeDragOffset = activeDragOffset
        renderer?.transientOverrides = transientOverrides
        renderer?.focusedLinearPointIndex = focusedLinearPointIndex
        renderer?.showDraftLinearHandles = isCreatingMultiPointLinear
        renderer?.highlightedQuoteRect = highlightedQuoteRect
        if case .lassoQuoting(let pts) = mode {
            renderer?.lassoQuotePoints = pts
        } else if renderer?.lassoQuotePoints.isEmpty == false {
            renderer?.lassoQuotePoints = []
        }
        renderer?.updateScene(
            document: sceneStore.document,
            camera: liveCamera,
            selectedIDs: sceneStore.selectedElementIDs,
            draftElement: draftElement,
            marqueeRect: marqueeRect,
            hiddenElementIDs: hiddenElementIDs,
            spatialIndex: sceneStore.spatialIndex,
            documentRevision: sceneStore.documentRevision
        )
    }

    func syncSelectionToRenderer() {
        focusedLinearPointIndex = nil
        pushTransientStateToRenderer()
    }

    private var isPointerGestureActive: Bool {
        switch mode {
        case .idle, .creatingMultiPointLinear:
            return false
        default:
            return true
        }
    }

    func panLive(screenDelta: CGSize) {
        liveCamera.pan(screenDelta: screenDelta)
        if !isPointerGestureActive {
            renderer?.setInteractiveRendering(true, settleAfter: 0.18)
        }
        renderer?.camera = liveCamera
        scheduleCameraFlush()
    }

    func zoomLive(screenPoint: CGPoint, factor: Double) {
        liveCamera.zoomAt(screenPoint: screenPoint, factor: factor)
        if !isPointerGestureActive {
            renderer?.setInteractiveRendering(true, settleAfter: 0.18)
        }
        renderer?.camera = liveCamera
        scheduleCameraFlush()
    }

    func flushCameraToStoreImmediately() {
        cameraFlushWorkItem?.cancel()
        cameraFlushWorkItem = nil
        if sceneStore.camera != liveCamera {
            lastSyncedStoreCamera = liveCamera
            sceneStore.camera = liveCamera
        }
    }

    private func scheduleCameraFlush() {
        cameraFlushWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.flushCameraToStoreImmediately()
        }
        cameraFlushWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: item)
    }

    // MARK: Pointer / Pencil Lifecycle

    func handlePointerDown(
        viewPoint: CGPoint,
        pressure: Double = 0.5,
        timestamp: TimeInterval = 0,
        additiveSelection: Bool = false
    ) {
        let camera = liveCamera
        let scenePoint = camera.screenToScene(viewPoint)
        let tolerance = max(8.0 / max(camera.zoom, 0.2), 6.0)

        // Circle-to-Quote AI lasso intercepts drag without modifying the scene document.
        if isLassoQuoteActive {
            focusedLinearPointIndex = nil
            mode = .lassoQuoting(points: [scenePoint])
            renderer?.lassoQuotePoints = [scenePoint]
            renderer?.setInteractiveRendering(true)
            pushTransientStateToRenderer()
            return
        }

        // While actively building a multi-point line/arrow, each click appends a new control vertex
        // (or closes a polygon if clicking near the starting vertex of a `.line`).
        if case .creatingMultiPointLinear(let tool, var points, _, let startBindingID) = mode {
            if sceneStore.activeTool == tool {
                let closeRadius = 12.0 / max(camera.zoom, 0.2)
                if tool == .line,
                   points.count >= 3,
                   let first = points.first,
                   hypot(Double(scenePoint.x - first.x), Double(scenePoint.y - first.y)) <= closeRadius {
                    points.append(first)
                    mode = .creatingMultiPointLinear(
                        tool: tool,
                        points: points,
                        hoverPoint: first,
                        startBindingID: startBindingID
                    )
                    finishMultiPointLinear(commitTrailingPoint: nil)
                    return
                }
                if let last = points.last,
                   hypot(Double(scenePoint.x - last.x), Double(scenePoint.y - last.y)) >= 2.0 {
                    points.append(scenePoint)
                }
                mode = .creatingMultiPointLinear(
                    tool: tool,
                    points: points,
                    hoverPoint: scenePoint,
                    startBindingID: startBindingID
                )
                draftElement = makeMultiPointLinearDraft(
                    tool: tool,
                    points: points,
                    hoverPoint: scenePoint,
                    startBindingID: startBindingID,
                    endBindingID: resolveEndBindingID(tool: tool, at: scenePoint, excluding: startBindingID, tolerance: tolerance)
                )
                pushTransientStateToRenderer()
                return
            } else {
                finishMultiPointLinear(commitTrailingPoint: nil, switchToSelect: false)
            }
        }

        switch sceneStore.activeTool {
        case .hand:
            focusedLinearPointIndex = nil
            mode = .panning(lastViewPoint: viewPoint)

        case .select:
            // 1. Check linear vertex & midpoint bend handles when a single `.line` or `.arrow` is selected.
            if sceneStore.selectedElementIDs.count == 1,
               let selected = sceneStore.selectedElements.first,
               (selected.type == .line || selected.type == .arrow) {
                if let vertexIdx = hitTestLinearVertex(at: scenePoint, for: selected, zoom: Float(camera.zoom)) {
                    let pts = ElementGeometry.linearScenePoints(of: selected)
                    focusedLinearPointIndex = vertexIdx
                    transientOverrides = [:]
                    mode = .draggingLinearPoint(
                        elementID: selected.id,
                        pointIndex: vertexIdx,
                        originalElement: selected,
                        initialPoints: pts,
                        currentPoints: pts,
                        insertedNewPoint: false,
                        roundnessOverride: nil,
                        startBindingOverride: nil,
                        endBindingOverride: nil
                    )
                } else if let segIdx = hitTestLinearMidpoint(at: scenePoint, for: selected, zoom: Float(camera.zoom)) {
                    var pts = ElementGeometry.linearScenePoints(of: selected)
                    let wasTwoPoint = pts.count == 2
                    let insertIdx = segIdx + 1
                    pts.insert(scenePoint, at: insertIdx)
                    let roundnessOverride: Roundness?? = wasTwoPoint ? .some(.proportional) : nil
                    focusedLinearPointIndex = insertIdx
                    transientOverrides = computeLinearPointOverrides(
                        original: selected,
                        points: pts,
                        roundnessOverride: roundnessOverride,
                        startBindingOverride: nil,
                        endBindingOverride: nil
                    )
                    mode = .draggingLinearPoint(
                        elementID: selected.id,
                        pointIndex: insertIdx,
                        originalElement: selected,
                        initialPoints: ElementGeometry.linearScenePoints(of: selected),
                        currentPoints: pts,
                        insertedNewPoint: true,
                        roundnessOverride: roundnessOverride,
                        startBindingOverride: nil,
                        endBindingOverride: nil
                    )
                } else if let hit = sceneStore.hitTest(at: scenePoint, tolerance: tolerance) {
                    focusedLinearPointIndex = nil
                    if additiveSelection {
                        sceneStore.selectElement(id: hit.id, additive: true)
                    } else if !sceneStore.selectedElementIDs.contains(hit.id) {
                        sceneStore.selectElement(id: hit.id, additive: false)
                    }
                    let (draggedIDs, partialArrowIDs) = collectDragParticipants(for: sceneStore.selectedElementIDs)
                    activeDragElementIDs = draggedIDs
                    activeDragOffset = .zero
                    transientOverrides = [:]
                    mode = .draggingSelection(
                        startScenePoint: scenePoint,
                        currentDelta: .zero,
                        draggedIDs: draggedIDs,
                        partialArrowIDs: partialArrowIDs
                    )
                } else {
                    focusedLinearPointIndex = nil
                    if !additiveSelection && !sceneStore.selectedElementIDs.isEmpty {
                        sceneStore.clearSelection()
                    }
                    marqueeRect = CGRect(origin: scenePoint, size: .zero)
                    mode = .marquee(startScenePoint: scenePoint)
                }
            } else if sceneStore.selectedElementIDs.count == 1,
               let selected = sceneStore.selectedElements.first,
               let hitHandle = hitTestHandle(at: scenePoint, for: selected, zoom: Float(camera.zoom)) {
                focusedLinearPointIndex = nil
                let box = ElementGeometry.boundingBox(of: selected)
                if hitHandle == .rotation {
                    let center = CGPoint(x: box.midX, y: box.midY)
                    let startAngle = atan2(Double(scenePoint.y - center.y), Double(scenePoint.x - center.x))
                    mode = .rotating(
                        elementID: selected.id,
                        center: center,
                        startPointerAngle: startAngle,
                        initialElementAngle: selected.angle,
                        currentAngle: selected.angle
                    )
                } else {
                    mode = .resizing(
                        elementID: selected.id,
                        handle: hitHandle,
                        initialBounds: box,
                        currentBounds: box
                    )
                }
            } else if let hit = sceneStore.hitTest(at: scenePoint, tolerance: tolerance) {
                focusedLinearPointIndex = nil
                // 2. Check element hit test (O(1) spatial hash grid).
                if additiveSelection {
                    sceneStore.selectElement(id: hit.id, additive: true)
                } else if !sceneStore.selectedElementIDs.contains(hit.id) {
                    sceneStore.selectElement(id: hit.id, additive: false)
                }
                let (draggedIDs, partialArrowIDs) = collectDragParticipants(for: sceneStore.selectedElementIDs)
                activeDragElementIDs = draggedIDs
                activeDragOffset = .zero
                transientOverrides = [:]
                mode = .draggingSelection(
                    startScenePoint: scenePoint,
                    currentDelta: .zero,
                    draggedIDs: draggedIDs,
                    partialArrowIDs: partialArrowIDs
                )
            } else {
                focusedLinearPointIndex = nil
                if !additiveSelection && !sceneStore.selectedElementIDs.isEmpty {
                    sceneStore.clearSelection()
                }
                marqueeRect = CGRect(origin: scenePoint, size: .zero)
                mode = .marquee(startScenePoint: scenePoint)
            }

        case .rectangle, .diamond, .ellipse, .arrow, .line:
            focusedLinearPointIndex = nil
            if !sceneStore.selectedElementIDs.isEmpty {
                sceneStore.clearSelection()
            }
            let startBindingID: String?
            if sceneStore.activeTool == .arrow {
                let candidate = sceneStore.hitTest(at: scenePoint, tolerance: tolerance)
                startBindingID = (candidate != nil && isBindableShape(candidate!)) ? candidate!.id : nil
            } else {
                startBindingID = nil
            }
            mode = .creatingShape(
                tool: sceneStore.activeTool,
                startScenePoint: scenePoint,
                startBindingID: startBindingID
            )
            draftElement = makeDraftElement(
                tool: sceneStore.activeTool,
                from: scenePoint,
                to: scenePoint,
                startBindingID: startBindingID,
                endBindingID: nil
            )

        case .text:
            flushCameraToStoreImmediately()
            let hit = sceneStore.hitTest(at: scenePoint, tolerance: tolerance)
            onRequestTextEdit?(scenePoint, hit)
            mode = .idle

        case .eraser:
            sceneStore.beginInteractiveEdit()
            mode = .erasing
            eraseElementIfHit(at: scenePoint, tolerance: tolerance * 1.4)

        case .freedraw:
            // Used on macOS or when PencilKit overlay is not active: O(1) incremental GPU ink ribbon.
            let first = FreehandPoint(point: scenePoint, pressure: pressure, timestamp: timestamp)
            mode = .drawingFreehand(points: [first])
            draftElement = nil
            renderer?.beginLiveFreedraw(
                at: scenePoint,
                pressure: pressure,
                strokeColorHex: sceneStore.activeStrokeColor,
                strokeWidth: sceneStore.activeStrokeWidth,
                opacity: sceneStore.activeOpacity,
                simulatePressure: true
            )
        }

        if isPointerGestureActive {
            renderer?.setInteractiveRendering(true)
        }
        pushTransientStateToRenderer()
    }

    func handlePointerMoved(
        viewPoint: CGPoint,
        pressure: Double = 0.5,
        timestamp: TimeInterval = 0
    ) {
        let camera = liveCamera
        let scenePoint = camera.screenToScene(viewPoint)
        let tolerance = max(8.0 / max(camera.zoom, 0.2), 6.0)

        // Circle-to-Quote AI lasso intercepts drag without modifying the scene document.
        if isLassoQuoteActive {
            focusedLinearPointIndex = nil
            mode = .lassoQuoting(points: [scenePoint])
            renderer?.lassoQuotePoints = [scenePoint]
            renderer?.setInteractiveRendering(true)
            pushTransientStateToRenderer()
            return
        }

        switch mode {
        case .idle:
            break

        case .panning(let lastViewPoint):
            let delta = CGSize(
                width: viewPoint.x - lastViewPoint.x,
                height: viewPoint.y - lastViewPoint.y
            )
            panLive(screenDelta: delta)
            mode = .panning(lastViewPoint: viewPoint)
            return

        case .draggingSelection(let startScenePoint, _, let draggedIDs, let partialArrowIDs):
            let dx = scenePoint.x - startScenePoint.x
            let dy = scenePoint.y - startScenePoint.y
            let delta = CGSize(width: dx, height: dy)
            activeDragElementIDs = draggedIDs
            activeDragOffset = SIMD2<Float>(Float(dx), Float(dy))
            if !partialArrowIDs.isEmpty {
                transientOverrides = computePartialArrowOverrides(
                    partialArrowIDs: partialArrowIDs,
                    draggedIDs: draggedIDs,
                    dx: Double(dx),
                    dy: Double(dy)
                )
            }
            mode = .draggingSelection(
                startScenePoint: startScenePoint,
                currentDelta: delta,
                draggedIDs: draggedIDs,
                partialArrowIDs: partialArrowIDs
            )

        case .draggingLinearPoint(
            let elementID,
            let pointIndex,
            let originalElement,
            let initialPoints,
            var currentPoints,
            let insertedNewPoint,
            let roundnessOverride,
            var startBindingOverride,
            var endBindingOverride
        ):
            guard pointIndex >= 0 && pointIndex < currentPoints.count else { break }
            var adjustedPoint = scenePoint
            if originalElement.type == .arrow && (pointIndex == 0 || pointIndex == currentPoints.count - 1) {
                let isStart = (pointIndex == 0)
                let oppositeBindingID = isStart ? originalElement.endBinding?.elementId : originalElement.startBinding?.elementId
                let candidate = sceneStore.hitTest(at: scenePoint, tolerance: tolerance)
                if let candidate, isBindableShape(candidate), candidate.id != oppositeBindingID {
                    let adjacent = isStart ? currentPoints[1] : currentPoints[currentPoints.count - 2]
                    adjustedPoint = ElementGeometry.anchorPoint(for: candidate, toward: adjacent, gap: 6.0)
                    let binding = ElementBinding(elementId: candidate.id, focus: 0, gap: 6)
                    if isStart {
                        startBindingOverride = .some(binding)
                    } else {
                        endBindingOverride = .some(binding)
                    }
                } else {
                    if isStart {
                        startBindingOverride = .some(nil)
                    } else {
                        endBindingOverride = .some(nil)
                    }
                }
            }
            currentPoints[pointIndex] = adjustedPoint
            transientOverrides = computeLinearPointOverrides(
                original: originalElement,
                points: currentPoints,
                roundnessOverride: roundnessOverride,
                startBindingOverride: startBindingOverride,
                endBindingOverride: endBindingOverride
            )
            mode = .draggingLinearPoint(
                elementID: elementID,
                pointIndex: pointIndex,
                originalElement: originalElement,
                initialPoints: initialPoints,
                currentPoints: currentPoints,
                insertedNewPoint: insertedNewPoint,
                roundnessOverride: roundnessOverride,
                startBindingOverride: startBindingOverride,
                endBindingOverride: endBindingOverride
            )

        case .creatingMultiPointLinear(let tool, let points, _, let startBindingID):
            let endBindingID = resolveEndBindingID(tool: tool, at: scenePoint, excluding: startBindingID, tolerance: tolerance)
            draftElement = makeMultiPointLinearDraft(
                tool: tool,
                points: points,
                hoverPoint: scenePoint,
                startBindingID: startBindingID,
                endBindingID: endBindingID
            )
            mode = .creatingMultiPointLinear(
                tool: tool,
                points: points,
                hoverPoint: scenePoint,
                startBindingID: startBindingID
            )

        case .resizing(let elementID, let handle, let initialBounds, _):
            let resized = computeResizedRect(from: initialBounds, handle: handle, to: scenePoint)
            transientOverrides = computeResizeOverrides(elementID: elementID, newBounds: resized)
            mode = .resizing(
                elementID: elementID,
                handle: handle,
                initialBounds: initialBounds,
                currentBounds: resized
            )

        case .rotating(let elementID, let center, let startPointerAngle, let initialElementAngle, _):
            let currentAngle = atan2(Double(scenePoint.y - center.y), Double(scenePoint.x - center.x))
            let newAngle = initialElementAngle + (currentAngle - startPointerAngle)
            transientOverrides = computeRotateOverrides(elementID: elementID, newAngle: newAngle)
            mode = .rotating(
                elementID: elementID,
                center: center,
                startPointerAngle: startPointerAngle,
                initialElementAngle: initialElementAngle,
                currentAngle: newAngle
            )

        case .creatingShape(let tool, let startScenePoint, let startBindingID):
            let endBindingID: String?
            if tool == .arrow {
                let candidate = sceneStore.hitTest(at: scenePoint, tolerance: tolerance)
                if let candidate, isBindableShape(candidate), candidate.id != startBindingID {
                    endBindingID = candidate.id
                } else {
                    endBindingID = nil
                }
            } else {
                endBindingID = nil
            }
            draftElement = makeDraftElement(
                tool: tool,
                from: startScenePoint,
                to: scenePoint,
                startBindingID: startBindingID,
                endBindingID: endBindingID
            )

        case .marquee(let startScenePoint):
            let rect = CGRect(
                x: min(startScenePoint.x, scenePoint.x),
                y: min(startScenePoint.y, scenePoint.y),
                width: abs(scenePoint.x - startScenePoint.x),
                height: abs(scenePoint.y - startScenePoint.y)
            )
            marqueeRect = rect
            let matched = sceneStore.spatialIndex.topLevelElementIDs(intersecting: rect)
            if matched != sceneStore.selectedElementIDs {
                sceneStore.selectedElementIDs = matched
            }

        case .erasing:
            eraseElementIfHit(at: scenePoint, tolerance: tolerance * 1.4)

        case .drawingFreehand(var points):
            if let last = points.last {
                let d = hypot(Double(scenePoint.x) - last.x, Double(scenePoint.y) - last.y)
                if d < 0.35 {
                    return
                }
            }
            points.append(FreehandPoint(point: scenePoint, pressure: pressure, timestamp: timestamp))
            mode = .drawingFreehand(points: points)
            renderer?.appendLiveFreedrawPoint(
                scenePoint,
                pressure: pressure,
                simulatePressure: true
            )
            return

        case .lassoQuoting(var points):
            if let last = points.last {
                let d = hypot(Double(scenePoint.x - last.x), Double(scenePoint.y - last.y))
                if d < 2.0 / max(liveCamera.zoom, 0.2) {
                    return
                }
            }
            points.append(scenePoint)
            mode = .lassoQuoting(points: points)
            renderer?.lassoQuotePoints = points
            return
        }

        pushTransientStateToRenderer()
    }

    func handlePointerUp(viewPoint: CGPoint) {
        let scenePoint = liveCamera.screenToScene(viewPoint)

        switch mode {
        case .idle:
            break

        case .panning:
            flushCameraToStoreImmediately()

        case .draggingSelection(_, let currentDelta, _, _):
            activeDragElementIDs = []
            activeDragOffset = .zero
            transientOverrides = [:]
            if abs(currentDelta.width) > 1e-6 || abs(currentDelta.height) > 1e-6 {
                sceneStore.moveElements(
                    ids: sceneStore.selectedElementIDs,
                    dx: Double(currentDelta.width),
                    dy: Double(currentDelta.height),
                    recordHistory: true
                )
            }

        case .draggingLinearPoint(
            let elementID,
            let pointIndex,
            _,
            let initialPoints,
            let currentPoints,
            let insertedNewPoint,
            let roundnessOverride,
            let startBindingOverride,
            let endBindingOverride
        ):
            transientOverrides = [:]
            let moved = insertedNewPoint || currentPoints != initialPoints
            if moved {
                sceneStore.setLinearPoints(
                    id: elementID,
                    absolutePoints: currentPoints,
                    roundness: roundnessOverride,
                    elbowed: insertedNewPoint ? false : nil,
                    startBinding: startBindingOverride,
                    endBinding: endBindingOverride,
                    recordHistory: true
                )
            }
            focusedLinearPointIndex = pointIndex

        case .resizing(let elementID, _, let initialBounds, let currentBounds):
            transientOverrides = [:]
            if currentBounds != initialBounds {
                sceneStore.resizeElement(id: elementID, newBounds: currentBounds, recordHistory: true)
            }

        case .rotating(let elementID, _, _, let initialElementAngle, let currentAngle):
            transientOverrides = [:]
            if abs(currentAngle - initialElementAngle) > 1e-6 {
                sceneStore.mutateElement(id: elementID, recordHistory: true) { el in
                    el.angle = currentAngle
                }
            }

        case .erasing:
            sceneStore.endInteractiveEdit()

        case .creatingShape(let tool, let startScenePoint, let startBindingID):
            let dist = hypot(Double(scenePoint.x - startScenePoint.x), Double(scenePoint.y - startScenePoint.y))
            if dist >= 3.0, let finalDraft = draftElement {
                commitCreatedShape(finalDraft, startBindingID: startBindingID, endBindingID: finalDraft.endBinding?.elementId)
                draftElement = nil
            } else if tool == .line || tool == .arrow {
                // Quick click starts multi-point line/arrow creation (click to add bends, double-click or Enter/Esc to finish).
                mode = .creatingMultiPointLinear(
                    tool: tool,
                    points: [startScenePoint],
                    hoverPoint: startScenePoint,
                    startBindingID: startBindingID
                )
                draftElement = makeMultiPointLinearDraft(
                    tool: tool,
                    points: [startScenePoint],
                    hoverPoint: startScenePoint,
                    startBindingID: startBindingID,
                    endBindingID: nil
                )
                pushTransientStateToRenderer()
                renderer?.setInteractiveRendering(false)
                return
            } else if (tool == .rectangle || tool == .diamond || tool == .ellipse)
                        && sceneStore.hitTest(at: startScenePoint, tolerance: 8.0) == nil {
                // Quick tap on empty canvas creates a neatly sized default shape centered on tap.
                let quickRect = CGRect(x: startScenePoint.x - 60, y: startScenePoint.y - 36, width: 120, height: 72)
                if let quick = makeDraftElement(
                    tool: tool,
                    from: quickRect.origin,
                    to: CGPoint(x: quickRect.maxX, y: quickRect.maxY),
                    startBindingID: nil,
                    endBindingID: nil
                ) {
                    commitCreatedShape(quick, startBindingID: nil, endBindingID: nil)
                }
                draftElement = nil
            } else {
                draftElement = nil
            }

        case .creatingMultiPointLinear:
            // Stay in multi-point mode between clicks; only double-click / Enter / Esc / close-loop finishes.
            pushTransientStateToRenderer()
            renderer?.setInteractiveRendering(false)
            return

        case .marquee:
            marqueeRect = nil

        case .drawingFreehand(let points):
            renderer?.clearLiveFreedraw()
            let epsilon = max(0.6, 1.2 / max(liveCamera.zoom, 0.25))
            if let finalStroke = FreehandConverter.toElement(
                points: points,
                strokeColor: sceneStore.activeStrokeColor,
                strokeWidth: sceneStore.activeStrokeWidth,
                opacity: sceneStore.activeOpacity,
                epsilon: epsilon,
                smoothPasses: 1,
                simulatePressure: true
            ) {
                sceneStore.addElement(finalStroke, select: false)
            }
            draftElement = nil

        case .lassoQuoting(let points):
            renderer?.lassoQuotePoints = []
            mode = .idle
            pushTransientStateToRenderer()
            renderer?.setInteractiveRendering(false)
            if points.count >= 3 {
                onLassoQuoteCompleted?(points)
            } else {
                onLassoQuoteCancelled?()
            }
            return
        }

        mode = .idle
        pushTransientStateToRenderer()
        renderer?.setInteractiveRendering(false)
    }

    func handlePointerCancelled() {
        switch mode {
        case .erasing:
            sceneStore.endInteractiveEdit()
        case .panning:
            flushCameraToStoreImmediately()
        case .drawingFreehand:
            renderer?.clearLiveFreedraw()
        case .lassoQuoting:
            renderer?.lassoQuotePoints = []
        default:
            break
        }
        activeDragElementIDs = []
        activeDragOffset = .zero
        transientOverrides = [:]
        draftElement = nil
        marqueeRect = nil
        mode = .idle
        pushTransientStateToRenderer()
        renderer?.setInteractiveRendering(false)
    }

    func handleDoubleTap(viewPoint: CGPoint) {
        if isCreatingMultiPointLinear {
            finishMultiPointLinear(commitTrailingPoint: nil)
            return
        }
        flushCameraToStoreImmediately()
        let scenePoint = liveCamera.screenToScene(viewPoint)

        // Double-clicking an interior control vertex on a multi-point line/arrow removes that bend point.
        if sceneStore.selectedElementIDs.count == 1,
           let selected = sceneStore.selectedElements.first,
           (selected.type == .line || selected.type == .arrow),
           let idx = hitTestLinearVertex(at: scenePoint, for: selected, zoom: Float(liveCamera.zoom)),
           let count = selected.packedPoints?.count,
           count > 2,
           idx > 0 && idx < count - 1 {
            if sceneStore.removeLinearControlPoint(id: selected.id, at: idx) {
                focusedLinearPointIndex = nil
                pushTransientStateToRenderer()
                return
            }
        }

        let tolerance = max(10.0 / max(liveCamera.zoom, 0.2), 6.0)
        let hit = sceneStore.hitTest(at: scenePoint, tolerance: tolerance)
        onRequestTextEdit?(scenePoint, hit)
    }

    /// Commits an in-progress multi-point line/arrow if it has at least 2 distinct points (or cancels otherwise).
    func finishMultiPointLinear(commitTrailingPoint: CGPoint? = nil, switchToSelect: Bool = true) {
        guard case .creatingMultiPointLinear(let tool, var points, let hoverPoint, let startBindingID) = mode else {
            return
        }
        if let trailing = commitTrailingPoint {
            if let last = points.last, hypot(Double(trailing.x - last.x), Double(trailing.y - last.y)) >= 2.0 {
                points.append(trailing)
            }
        } else if points.count == 1,
                  hypot(Double(hoverPoint.x - points[0].x), Double(hoverPoint.y - points[0].y)) >= 3.0 {
            points.append(hoverPoint)
        }

        mode = .idle
        draftElement = nil

        if points.count >= 2 {
            let tolerance = max(8.0 / max(liveCamera.zoom, 0.2), 6.0)
            let endBindingID = resolveEndBindingID(tool: tool, at: points[points.count - 1], excluding: startBindingID, tolerance: tolerance)
            if let finalEl = makeMultiPointLinearElement(
                tool: tool,
                points: points,
                startBindingID: startBindingID,
                endBindingID: endBindingID
            ) {
                commitCreatedShape(finalEl, startBindingID: startBindingID, endBindingID: endBindingID, switchToSelect: switchToSelect)
            }
        }
        pushTransientStateToRenderer()
        renderer?.setInteractiveRendering(false)
    }

    /// Deletes the focused interior linear bend point (if a bend vertex on a 3+ point line is focused),
    /// undoes the last clicked vertex during multi-point creation, or deletes all selected elements.
    /// Returns `true` if a delete action was performed.
    @discardableResult
    func handleDeleteKey() -> Bool {
        if case .creatingMultiPointLinear(let tool, var points, let hoverPoint, let startBindingID) = mode {
            if points.count > 1 {
                points.removeLast()
                mode = .creatingMultiPointLinear(
                    tool: tool,
                    points: points,
                    hoverPoint: hoverPoint,
                    startBindingID: startBindingID
                )
                draftElement = makeMultiPointLinearDraft(
                    tool: tool,
                    points: points,
                    hoverPoint: hoverPoint,
                    startBindingID: startBindingID,
                    endBindingID: nil
                )
            } else {
                mode = .idle
                draftElement = nil
            }
            pushTransientStateToRenderer()
            return true
        }

        // If the user explicitly clicked an interior bend vertex on a 3+ point line/arrow, Delete removes that bend vertex.
        if sceneStore.selectedElementIDs.count == 1,
           let single = sceneStore.selectedElements.first,
           (single.type == .line || single.type == .arrow),
           let focusedIdx = focusedLinearPointIndex,
           let count = single.packedPoints?.count,
           count > 2,
           focusedIdx > 0 && focusedIdx < count - 1 {
            if sceneStore.removeLinearControlPoint(id: single.id, at: focusedIdx) {
                focusedLinearPointIndex = nil
                pushTransientStateToRenderer()
                return true
            }
        }

        guard !sceneStore.selectedElementIDs.isEmpty else {
            return false
        }
        focusedLinearPointIndex = nil
        activeDragElementIDs = []
        activeDragOffset = .zero
        transientOverrides = [:]
        sceneStore.deleteElements(ids: sceneStore.selectedElementIDs)
        pushTransientStateToRenderer()
        return true
    }

    func handleHover(viewPoint: CGPoint?) {
        guard let viewPoint else {
            lastHoverScenePoint = nil
            if renderer?.hoverCursorScenePoint != nil {
                renderer?.hoverCursorScenePoint = nil
            }
            return
        }
        let scenePt = liveCamera.screenToScene(viewPoint)
        lastHoverScenePoint = scenePt

        if showsMetalHoverCursor {
            renderer?.hoverCursorScenePoint = scenePt
            switch sceneStore.activeTool {
            case .eraser:
                renderer?.hoverCursorRadius = 11.0
            case .freedraw:
                renderer?.hoverCursorRadius = Float(max(3.0, sceneStore.activeStrokeWidth * 1.5))
            default:
                renderer?.hoverCursorRadius = 5.5
            }
        } else if renderer?.hoverCursorScenePoint != nil {
            renderer?.hoverCursorScenePoint = nil
        }

        if case .creatingMultiPointLinear(let tool, let points, _, let startBindingID) = mode {
            let tolerance = max(8.0 / max(liveCamera.zoom, 0.2), 6.0)
            let endBindingID = resolveEndBindingID(tool: tool, at: scenePt, excluding: startBindingID, tolerance: tolerance)
            mode = .creatingMultiPointLinear(
                tool: tool,
                points: points,
                hoverPoint: scenePt,
                startBindingID: startBindingID
            )
            draftElement = makeMultiPointLinearDraft(
                tool: tool,
                points: points,
                hoverPoint: scenePt,
                startBindingID: startBindingID,
                endBindingID: endBindingID
            )
            pushTransientStateToRenderer()
        }
    }

    func performCopy() {
        lastHoverAtCopy = lastHoverScenePoint
        onCopySelection?()
    }

    func performCut() {
        lastHoverAtCopy = lastHoverScenePoint
        onCutSelection?()
        pushTransientStateToRenderer()
    }

    func performPaste() {
        flushCameraToStoreImmediately()
        // If the cursor moved substantially since copying (e.g. user pointed somewhere else),
        // paste right under the cursor; otherwise pass nil so consecutive pastes cascade cleanly.
        let targetPoint: CGPoint?
        if let hover = lastHoverScenePoint {
            if let copyPt = lastHoverAtCopy {
                let moved = hypot(hover.x - copyPt.x, hover.y - copyPt.y)
                targetPoint = moved > 24.0 ? hover : nil
            } else {
                targetPoint = hover
            }
        } else {
            targetPoint = nil
        }
        lastHoverAtCopy = lastHoverScenePoint
        onPasteClipboard?(targetPoint)
        pushTransientStateToRenderer()
    }

    // MARK: Private Geometry & Zero-Copy Drag Helpers

    private func pushTransientStateToRenderer() {
        renderer?.activeDragElementIDs = activeDragElementIDs
        renderer?.activeDragOffset = activeDragOffset
        renderer?.transientOverrides = transientOverrides
        renderer?.focusedLinearPointIndex = focusedLinearPointIndex
        renderer?.showDraftLinearHandles = isCreatingMultiPointLinear
        renderer?.highlightedQuoteRect = highlightedQuoteRect
        if case .lassoQuoting(let pts) = mode {
            renderer?.lassoQuotePoints = pts
        } else if renderer?.lassoQuotePoints.isEmpty == false {
            renderer?.lassoQuotePoints = []
        }
        renderer?.updateScene(
            document: sceneStore.document,
            camera: liveCamera,
            selectedIDs: sceneStore.selectedElementIDs,
            draftElement: draftElement,
            marqueeRect: marqueeRect,
            hiddenElementIDs: hiddenElementIDs,
            spatialIndex: sceneStore.spatialIndex,
            documentRevision: sceneStore.documentRevision
        )
    }

    private func collectDragParticipants(for selectedIDs: Set<String>) -> (dragged: Set<String>, partialArrows: Set<String>) {
        var dragged = selectedIDs
        let active = sceneStore.document.activeElements

        for el in active {
            if let cid = el.containerId, selectedIDs.contains(cid) {
                dragged.insert(el.id)
            }
        }

        var translatedArrows: Set<String> = []
        var partialArrows: Set<String> = []
        for el in active where el.type == .arrow || el.type == .line {
            if dragged.contains(el.id) { continue }
            let sMoved = el.startBinding.map { dragged.contains($0.elementId) } ?? false
            let eMoved = el.endBinding.map { dragged.contains($0.elementId) } ?? false
            if sMoved && eMoved {
                dragged.insert(el.id)
                translatedArrows.insert(el.id)
            } else if sMoved || eMoved {
                partialArrows.insert(el.id)
            }
        }

        if !translatedArrows.isEmpty {
            for el in active {
                if let cid = el.containerId, translatedArrows.contains(cid) {
                    dragged.insert(el.id)
                }
            }
        }
        return (dragged, partialArrows)
    }

    private func computePartialArrowOverrides(
        partialArrowIDs: Set<String>,
        draggedIDs: Set<String>,
        dx: Double,
        dy: Double
    ) -> [String: ExcalidrawElement] {
        var overrides: [String: ExcalidrawElement] = [:]
        let active = sceneStore.document.activeElements
        var byID: [String: ExcalidrawElement] = [:]
        for el in active {
            var copy = el
            if draggedIDs.contains(el.id) {
                copy.x += dx
                copy.y += dy
            }
            byID[el.id] = copy
        }

        for arrowID in partialArrowIDs {
            guard var arrow = byID[arrowID], var pts = arrow.packedPoints, pts.count >= 2 else { continue }
            let oldOrigin = CGPoint(x: arrow.x, y: arrow.y)
            let startShape = arrow.startBinding.flatMap { byID[$0.elementId] }
            let endShape = arrow.endBinding.flatMap { byID[$0.elementId] }

            var absStart = CGPoint(x: oldOrigin.x + pts[0].x, y: oldOrigin.y + pts[0].y)
            var absEnd = CGPoint(x: oldOrigin.x + pts[pts.count - 1].x, y: oldOrigin.y + pts[pts.count - 1].y)

            if let sShape = startShape {
                let target: CGPoint
                if let eShape = endShape {
                    let eBox = ElementGeometry.boundingBox(of: eShape)
                    target = CGPoint(x: eBox.midX, y: eBox.midY)
                } else {
                    target = absEnd
                }
                absStart = ElementGeometry.anchorPoint(for: sShape, toward: target, gap: arrow.startBinding?.gap ?? 6.0)
            }
            if let eShape = endShape {
                let target: CGPoint
                if let sShape = startShape {
                    let sBox = ElementGeometry.boundingBox(of: sShape)
                    target = CGPoint(x: sBox.midX, y: sBox.midY)
                } else {
                    target = absStart
                }
                absEnd = ElementGeometry.anchorPoint(for: eShape, toward: target, gap: arrow.endBinding?.gap ?? 6.0)
            }

            arrow.x = Double(absStart.x)
            arrow.y = Double(absStart.y)
            pts[0] = SIMD2<Double>(0, 0)
            pts[pts.count - 1] = SIMD2<Double>(Double(absEnd.x - absStart.x), Double(absEnd.y - absStart.y))
            arrow.packedPoints = pts
            var minX = pts[0].x, maxX = pts[0].x
            var minY = pts[0].y, maxY = pts[0].y
            for p in pts {
                minX = min(minX, p.x); maxX = max(maxX, p.x)
                minY = min(minY, p.y); maxY = max(maxY, p.y)
            }
            arrow.width = maxX - minX
            arrow.height = maxY - minY
            overrides[arrow.id] = arrow

            for el in active where el.containerId == arrow.id {
                overrides[el.id] = el
            }
        }
        return overrides
    }

    private func computeResizeOverrides(elementID: String, newBounds: CGRect) -> [String: ExcalidrawElement] {
        guard var target = sceneStore.document.element(withID: elementID), !target.isDeleted else {
            return [:]
        }
        let normalized = newBounds.standardized
        let oldBox = ElementGeometry.boundingBox(of: target)
        if var packed = target.packedPoints, !packed.isEmpty {
            let oldW = max(Double(oldBox.width), 1.0)
            let oldH = max(Double(oldBox.height), 1.0)
            let scaleX = max(Double(normalized.width), 1.0) / oldW
            let scaleY = max(Double(normalized.height), 1.0) / oldH
            let originX = Double(oldBox.minX)
            let originY = Double(oldBox.minY)
            for idx in packed.indices {
                let absX = target.x + packed[idx].x
                let absY = target.y + packed[idx].y
                packed[idx] = SIMD2<Double>((absX - originX) * scaleX, (absY - originY) * scaleY)
            }
            target.x = Double(normalized.minX)
            target.y = Double(normalized.minY)
            target.width = Double(normalized.width)
            target.height = Double(normalized.height)
            target.packedPoints = packed
        } else {
            target.x = Double(normalized.minX)
            target.y = Double(normalized.minY)
            target.width = max(Double(normalized.width), 4.0)
            target.height = max(Double(normalized.height), 4.0)
        }

        var overrides: [String: ExcalidrawElement] = [target.id: target]
        for el in sceneStore.document.activeElements where el.containerId == target.id {
            var label = el
            label.x = Double(normalized.midX) - label.width * 0.5
            label.y = Double(normalized.midY) - label.height * 0.5
            overrides[label.id] = label
        }
        return overrides
    }

    private func computeRotateOverrides(elementID: String, newAngle: Double) -> [String: ExcalidrawElement] {
        guard var target = sceneStore.document.element(withID: elementID), !target.isDeleted else {
            return [:]
        }
        target.angle = newAngle
        var overrides: [String: ExcalidrawElement] = [target.id: target]
        for el in sceneStore.document.activeElements where el.containerId == target.id {
            overrides[el.id] = el
        }
        return overrides
    }

    private func isBindableShape(_ element: ExcalidrawElement) -> Bool {
        element.type == .rectangle || element.type == .diamond || element.type == .ellipse
    }

    private func eraseElementIfHit(at scenePoint: CGPoint, tolerance: Double) {
        if let hit = sceneStore.hitTest(at: scenePoint, tolerance: tolerance) {
            sceneStore.deleteElements(ids: [hit.id], recordHistory: false)
        }
    }

    private func commitCreatedShape(
        _ element: ExcalidrawElement,
        startBindingID: String?,
        endBindingID: String?,
        switchToSelect: Bool = true
    ) {
        sceneStore.beginInteractiveEdit()
        sceneStore.addElement(element, select: true, recordHistory: false)

        if element.type == .arrow {
            if let sID = startBindingID {
                sceneStore.mutateElement(id: sID, recordHistory: false) { shape in
                    var bound = shape.boundElements ?? []
                    if !bound.contains(where: { $0.id == element.id }) {
                        bound.append(BoundElement(id: element.id, type: "arrow"))
                        shape.boundElements = bound
                    }
                }
            }
            if let eID = endBindingID {
                sceneStore.mutateElement(id: eID, recordHistory: false) { shape in
                    var bound = shape.boundElements ?? []
                    if !bound.contains(where: { $0.id == element.id }) {
                        bound.append(BoundElement(id: element.id, type: "arrow"))
                        shape.boundElements = bound
                    }
                }
            }
        }
        sceneStore.endInteractiveEdit()
        // Match web Excalidraw default behavior: return to Select after drawing a shape
        // so the user can immediately drag, bend, resize, press Return, or Delete it.
        if switchToSelect {
            sceneStore.activeTool = .select
        }
    }

    private func resolveEndBindingID(
        tool: ToolType,
        at scenePoint: CGPoint,
        excluding startBindingID: String?,
        tolerance: Double
    ) -> String? {
        guard tool == .arrow else { return nil }
        let candidate = sceneStore.hitTest(at: scenePoint, tolerance: tolerance)
        if let candidate, isBindableShape(candidate), candidate.id != startBindingID {
            return candidate.id
        }
        return nil
    }

    private func makeMultiPointLinearDraft(
        tool: ToolType,
        points: [CGPoint],
        hoverPoint: CGPoint,
        startBindingID: String?,
        endBindingID: String?
    ) -> ExcalidrawElement? {
        var previewPts = points
        if let last = previewPts.last {
            if hypot(Double(hoverPoint.x - last.x), Double(hoverPoint.y - last.y)) >= 1.0 || previewPts.count == 1 {
                previewPts.append(hoverPoint)
            }
        }
        return makeMultiPointLinearElement(
            tool: tool,
            points: previewPts,
            startBindingID: startBindingID,
            endBindingID: endBindingID
        )
    }

    private func makeMultiPointLinearElement(
        tool: ToolType,
        points rawPoints: [CGPoint],
        startBindingID: String?,
        endBindingID: String?
    ) -> ExcalidrawElement? {
        guard rawPoints.count >= 2 else { return nil }
        var pts = rawPoints

        if tool == .arrow {
            let startShape = startBindingID.flatMap { sceneStore.document.element(withID: $0) }
            let endShape = endBindingID.flatMap { sceneStore.document.element(withID: $0) }
            if let sShape = startShape {
                let target = pts.count >= 3 ? pts[1] : (endShape.map { CGPoint(x: ElementGeometry.boundingBox(of: $0).midX, y: ElementGeometry.boundingBox(of: $0).midY) } ?? pts[pts.count - 1])
                pts[0] = ElementGeometry.anchorPoint(for: sShape, toward: target, gap: 6.0)
            }
            if let eShape = endShape {
                let target = pts.count >= 3 ? pts[pts.count - 2] : (startShape.map { CGPoint(x: ElementGeometry.boundingBox(of: $0).midX, y: ElementGeometry.boundingBox(of: $0).midY) } ?? pts[0])
                pts[pts.count - 1] = ElementGeometry.anchorPoint(for: eShape, toward: target, gap: 6.0)
            }
        }

        let norm = ElementGeometry.normalizedLinearPoints(pts)
        let relPairs = norm.packed.map { [$0.x, $0.y] }
        let roundness: Roundness? = sceneStore.activeLinearCurved ? .proportional : nil

        if tool == .arrow {
            return ExcalidrawElement.makeArrow(
                x: Double(norm.origin.x),
                y: Double(norm.origin.y),
                points: relPairs,
                strokeColor: sceneStore.activeStrokeColor,
                strokeWidth: sceneStore.activeStrokeWidth,
                strokeStyle: sceneStore.activeStrokeStyle,
                roughness: sceneStore.activeRoughness,
                opacity: sceneStore.activeOpacity,
                startBinding: startBindingID.map { ElementBinding(elementId: $0, focus: 0, gap: 6) },
                endBinding: endBindingID.map { ElementBinding(elementId: $0, focus: 0, gap: 6) },
                elbowed: false,
                roundness: roundness
            )
        } else {
            return ExcalidrawElement.makeLine(
                x: Double(norm.origin.x),
                y: Double(norm.origin.y),
                points: relPairs,
                strokeColor: sceneStore.activeStrokeColor,
                backgroundColor: sceneStore.activeBackgroundColor,
                strokeWidth: sceneStore.activeStrokeWidth,
                strokeStyle: sceneStore.activeStrokeStyle,
                roughness: sceneStore.activeRoughness,
                opacity: sceneStore.activeOpacity,
                roundness: roundness
            )
        }
    }

    private func computeLinearPointOverrides(
        original: ExcalidrawElement,
        points: [CGPoint],
        roundnessOverride: Roundness??,
        startBindingOverride: ElementBinding??,
        endBindingOverride: ElementBinding??
    ) -> [String: ExcalidrawElement] {
        guard points.count >= 2 else { return [:] }
        var updated = original
        let norm = ElementGeometry.normalizedLinearPoints(points)
        updated.x = Double(norm.origin.x)
        updated.y = Double(norm.origin.y)
        updated.packedPoints = norm.packed
        updated.width = max(norm.width, original.type == .arrow ? 1.0 : 0.0)
        updated.height = norm.height
        updated.angle = 0
        if let roundnessOverride {
            updated.roundness = roundnessOverride
            updated.elbowed = false
        }
        if let startBindingOverride {
            updated.startBinding = startBindingOverride
        }
        if let endBindingOverride {
            updated.endBinding = endBindingOverride
        }

        var overrides: [String: ExcalidrawElement] = [updated.id: updated]
        let mid = ElementGeometry.linearArcMidpoint(of: updated)
        for el in sceneStore.document.activeElements where el.containerId == updated.id {
            var label = el
            label.x = Double(mid.x) - label.width * 0.5
            label.y = Double(mid.y) - label.height * 0.5
            overrides[label.id] = label
        }
        return overrides
    }

    private func hitTestLinearVertex(
        at scenePoint: CGPoint,
        for element: ExcalidrawElement,
        zoom: Float
    ) -> Int? {
        let pts = ElementGeometry.linearScenePoints(of: element)
        let hitRadius = Double(13.0 / max(zoom, 0.1))
        var bestIdx: Int?
        var bestDist = hitRadius
        for (idx, pt) in pts.enumerated() {
            let d = hypot(Double(scenePoint.x - pt.x), Double(scenePoint.y - pt.y))
            if d <= bestDist {
                bestDist = d
                bestIdx = idx
            }
        }
        return bestIdx
    }

    private func hitTestLinearMidpoint(
        at scenePoint: CGPoint,
        for element: ExcalidrawElement,
        zoom: Float
    ) -> Int? {
        let mids = ElementGeometry.linearSegmentMidpoints(of: element)
        let hitRadius = Double(12.0 / max(zoom, 0.1))
        var bestIdx: Int?
        var bestDist = hitRadius
        for (idx, pt) in mids.enumerated() {
            let d = hypot(Double(scenePoint.x - pt.x), Double(scenePoint.y - pt.y))
            if d <= bestDist {
                bestDist = d
                bestIdx = idx
            }
        }
        return bestIdx
    }

    private func makeDraftElement(
        tool: ToolType,
        from start: CGPoint,
        to end: CGPoint,
        startBindingID: String?,
        endBindingID: String?
    ) -> ExcalidrawElement? {
        let minX = min(Double(start.x), Double(end.x))
        let minY = min(Double(start.y), Double(end.y))
        let width = abs(Double(end.x - start.x))
        let height = abs(Double(end.y - start.y))

        let stroke = sceneStore.activeStrokeColor
        let bg = sceneStore.activeBackgroundColor
        let fill = sceneStore.activeFillStyle
        let sw = sceneStore.activeStrokeWidth
        let ss = sceneStore.activeStrokeStyle
        let rough = sceneStore.activeRoughness
        let opacity = sceneStore.activeOpacity

        switch tool {
        case .rectangle:
            return ExcalidrawElement.makeRectangle(
                x: minX,
                y: minY,
                width: max(width, 2.0),
                height: max(height, 2.0),
                strokeColor: stroke,
                backgroundColor: bg,
                fillStyle: fill,
                strokeWidth: sw,
                strokeStyle: ss,
                roughness: rough,
                opacity: opacity
            )

        case .diamond:
            return ExcalidrawElement.makeDiamond(
                x: minX,
                y: minY,
                width: max(width, 2.0),
                height: max(height, 2.0),
                strokeColor: stroke,
                backgroundColor: bg,
                fillStyle: fill,
                strokeWidth: sw,
                strokeStyle: ss,
                roughness: rough,
                opacity: opacity
            )

        case .ellipse:
            return ExcalidrawElement.makeEllipse(
                x: minX,
                y: minY,
                width: max(width, 2.0),
                height: max(height, 2.0),
                strokeColor: stroke,
                backgroundColor: bg,
                fillStyle: fill,
                strokeWidth: sw,
                strokeStyle: ss,
                roughness: rough,
                opacity: opacity
            )

        case .line:
            return ExcalidrawElement.makeLine(
                x: Double(start.x),
                y: Double(start.y),
                points: [[0, 0], [Double(end.x - start.x), Double(end.y - start.y)]],
                strokeColor: stroke,
                backgroundColor: bg,
                strokeWidth: sw,
                strokeStyle: ss,
                roughness: rough,
                opacity: opacity,
                roundness: sceneStore.activeLinearCurved ? .proportional : nil
            )

        case .arrow:
            var anchorStart = start
            var anchorEnd = end
            let startShape = startBindingID.flatMap { sceneStore.document.element(withID: $0) }
            let endShape = endBindingID.flatMap { sceneStore.document.element(withID: $0) }

            if let sShape = startShape {
                let target: CGPoint
                if let eShape = endShape {
                    let eBox = ElementGeometry.boundingBox(of: eShape)
                    target = CGPoint(x: eBox.midX, y: eBox.midY)
                } else {
                    target = end
                }
                anchorStart = ElementGeometry.anchorPoint(for: sShape, toward: target, gap: 6.0)
            }
            if let eShape = endShape {
                let target: CGPoint
                if let sShape = startShape {
                    let sBox = ElementGeometry.boundingBox(of: sShape)
                    target = CGPoint(x: sBox.midX, y: sBox.midY)
                } else {
                    target = anchorStart
                }
                anchorEnd = ElementGeometry.anchorPoint(for: eShape, toward: target, gap: 6.0)
            }

            let startBind = startBindingID.map { ElementBinding(elementId: $0, focus: 0, gap: 6) }
            let endBind = endBindingID.map { ElementBinding(elementId: $0, focus: 0, gap: 6) }

            return ExcalidrawElement.makeArrow(
                x: Double(anchorStart.x),
                y: Double(anchorStart.y),
                points: [[0, 0], [Double(anchorEnd.x - anchorStart.x), Double(anchorEnd.y - anchorStart.y)]],
                strokeColor: stroke,
                strokeWidth: sw,
                strokeStyle: ss,
                roughness: rough,
                opacity: opacity,
                startBinding: startBind,
                endBinding: endBind,
                roundness: sceneStore.activeLinearCurved ? .proportional : nil
            )

        default:
            return nil
        }
    }

    private func hitTestHandle(
        at scenePoint: CGPoint,
        for element: ExcalidrawElement,
        zoom: Float
    ) -> SelectionHandleKind? {
        let bounds = ElementGeometry.rotatedBoundingBox(of: element)
        let handles = Tessellator.selectionHandlePositions(for: bounds, zoom: max(zoom, 0.1))
        let hitRadius = Double(14.0 / max(zoom, 0.1))
        let px = Double(scenePoint.x)
        let py = Double(scenePoint.y)

        for (kind, pos) in handles {
            if hypot(px - Double(pos.x), py - Double(pos.y)) <= hitRadius {
                return kind
            }
        }
        return nil
    }

    private func computeResizedRect(
        from original: CGRect,
        handle: SelectionHandleKind,
        to point: CGPoint
    ) -> CGRect {
        var minX = original.minX
        var maxX = original.maxX
        var minY = original.minY
        var maxY = original.maxY

        switch handle {
        case .topLeft:
            minX = point.x; minY = point.y
        case .top:
            minY = point.y
        case .topRight:
            maxX = point.x; minY = point.y
        case .right:
            maxX = point.x
        case .bottomRight:
            maxX = point.x; maxY = point.y
        case .bottom:
            maxY = point.y
        case .bottomLeft:
            minX = point.x; maxY = point.y
        case .left:
            minX = point.x
        case .rotation:
            return original
        }

        let x = min(minX, maxX)
        let y = min(minY, maxY)
        let w = max(abs(maxX - minX), 8.0)
        let h = max(abs(maxY - minY), 8.0)
        return CGRect(x: x, y: y, width: w, height: h)
    }
}

// MARK: - iOS / iPadOS 120Hz ProMotion Metal View (UIKit)

#if canImport(UIKit)

/// Custom `MTKView` supporting 120Hz ProMotion rendering, direct Apple Pencil touch handling
/// with finger palm rejection, `UIPencilInteraction` double-tap toggle, `UIHoverGestureRecognizer`
/// hover cursor preview, pinch-to-zoom, two-finger pan, and double-tap text editing.
final class InteractiveMetalUIView: MTKView, UIGestureRecognizerDelegate, UIPencilInteractionDelegate {
    var interactionController: CanvasInteractionController?
    var applePencilOnlyDrawing: Bool = true
    var onViewportSizeChanged: ((CGSize) -> Void)?

    private var activeDrawingTouch: UITouch?
    private var activeFingerPanTouch: UITouch?
    private var lastFingerPanPoint: CGPoint = .zero
    private var lastReportedSize: CGSize = .zero

    override init(frame frameRect: CGRect, device: MTLDevice?) {
        super.init(frame: frameRect, device: device)
        commonSetup()
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func commonSetup() {
        isMultipleTouchEnabled = true
        backgroundColor = .clear

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self
        addGestureRecognizer(pinch)

        let twoFingerPan = UIPanGestureRecognizer(target: self, action: #selector(handleTwoFingerPan(_:)))
        twoFingerPan.minimumNumberOfTouches = 2
        twoFingerPan.maximumNumberOfTouches = 2
        twoFingerPan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        twoFingerPan.delegate = self
        addGestureRecognizer(twoFingerPan)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.cancelsTouchesInView = false
        doubleTap.delegate = self
        addGestureRecognizer(doubleTap)

        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
        addGestureRecognizer(hover)

        let pencilInteraction = UIPencilInteraction()
        pencilInteraction.delegate = self
        addInteraction(pencilInteraction)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != lastReportedSize && bounds.size.width > 0 && bounds.size.height > 0 {
            lastReportedSize = bounds.size
            onViewportSizeChanged?(bounds.size)
        }
    }

    // MARK: Direct Touch & Apple Pencil Palm Rejection

    private func shouldUseTouchForTool(_ touch: UITouch) -> Bool {
        guard let tool = interactionController?.sceneStore.activeTool else { return false }
        if touch.type == .pencil {
            return true
        }
        if !applePencilOnlyDrawing {
            return true
        }
        // When Apple Pencil palm rejection is enabled, fingers still operate Select & Hand tools,
        // while drawing/erasing tools stay reserved for Apple Pencil (fingers gracefully pan).
        return tool == .select || tool == .hand || tool == .text
    }

    override var canBecomeFirstResponder: Bool { true }

    override var keyCommands: [UIKeyCommand]? {
        guard interactionController?.isInlineTextEditing != true else { return nil }
        return [
            UIKeyCommand(input: "\u{8}", modifierFlags: [], action: #selector(handleHardwareDeleteKey)),
            UIKeyCommand(input: UIKeyCommand.inputDelete, modifierFlags: [], action: #selector(handleHardwareDeleteKey)),
            UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(handleHardwareReturnKey)),
            UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(handleHardwareEscapeKey)),
        ]
    }

    @objc private func handleHardwareDeleteKey() {
        _ = interactionController?.handleDeleteKey()
    }

    @objc private func handleHardwareReturnKey() {
        if interactionController?.isCreatingMultiPointLinear == true {
            interactionController?.finishMultiPointLinear(commitTrailingPoint: nil)
        }
    }

    @objc private func handleHardwareEscapeKey() {
        guard let controller = interactionController else { return }
        if controller.isCreatingMultiPointLinear {
            controller.finishMultiPointLinear(commitTrailingPoint: nil)
        } else {
            controller.handlePointerCancelled()
            controller.sceneStore.clearSelection()
            controller.sceneStore.activeTool = .select
            controller.syncSelectionToRenderer()
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        becomeFirstResponder()
        guard let controller = interactionController else { return }

        // If two or more direct finger touches are down, let pinch/two-finger pan take over cleanly.
        let totalActive = event?.allTouches?.filter { $0.phase != .ended && $0.phase != .cancelled } ?? touches
        if totalActive.count >= 2 && totalActive.allSatisfy({ $0.type != .pencil }) {
            if activeDrawingTouch != nil {
                activeDrawingTouch = nil
                controller.handlePointerCancelled()
            }
            activeFingerPanTouch = nil
            return
        }

        // Prioritize an incoming Apple Pencil touch over any palm/finger touch.
        if let pencilTouch = touches.first(where: { $0.type == .pencil }) {
            activeFingerPanTouch = nil
            activeDrawingTouch = pencilTouch
            let loc = pencilTouch.preciseLocation(in: self)
            let pressure = normalizedPressure(for: pencilTouch)
            controller.handlePointerDown(viewPoint: loc, pressure: pressure, timestamp: pencilTouch.timestamp)
            return
        }

        guard activeDrawingTouch == nil, let touch = touches.first else { return }
        let loc = touch.location(in: self)

        if shouldUseTouchForTool(touch) {
            activeDrawingTouch = touch
            controller.handlePointerDown(viewPoint: loc, pressure: 0.5, timestamp: touch.timestamp)
        } else {
            // Palm rejection fallback: single finger pans the infinite canvas instead of scribbling.
            activeFingerPanTouch = touch
            lastFingerPanPoint = loc
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let controller = interactionController else { return }

        if let drawingTouch = activeDrawingTouch, touches.contains(drawingTouch) {
            let coalesced = event?.coalescedTouches(for: drawingTouch) ?? [drawingTouch]
            for sample in coalesced {
                let loc = sample.type == .pencil ? sample.preciseLocation(in: self) : sample.location(in: self)
                let pressure = normalizedPressure(for: sample)
                controller.handlePointerMoved(viewPoint: loc, pressure: pressure, timestamp: sample.timestamp)
            }
            return
        }

        if let panTouch = activeFingerPanTouch, touches.contains(panTouch) {
            let loc = panTouch.location(in: self)
            let delta = CGSize(width: loc.x - lastFingerPanPoint.x, height: loc.y - lastFingerPanPoint.y)
            lastFingerPanPoint = loc
            controller.panLive(screenDelta: delta)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let controller = interactionController else { return }

        if let drawingTouch = activeDrawingTouch, touches.contains(drawingTouch) {
            let loc = drawingTouch.type == .pencil
                ? drawingTouch.preciseLocation(in: self)
                : drawingTouch.location(in: self)
            activeDrawingTouch = nil
            controller.handlePointerUp(viewPoint: loc)
            return
        }

        if let panTouch = activeFingerPanTouch, touches.contains(panTouch) {
            activeFingerPanTouch = nil
            controller.flushCameraToStoreImmediately()
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let drawingTouch = activeDrawingTouch, touches.contains(drawingTouch) {
            activeDrawingTouch = nil
            interactionController?.handlePointerCancelled()
        }
        if let panTouch = activeFingerPanTouch, touches.contains(panTouch) {
            activeFingerPanTouch = nil
        }
    }

    private func normalizedPressure(for touch: UITouch) -> Double {
        guard touch.maximumPossibleForce > 0.001 else { return 0.5 }
        return min(max(Double(touch.force / touch.maximumPossibleForce), 0.1), 1.0)
    }

    // MARK: Gestures & Apple Pencil Interactions

    @objc private func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
        guard let controller = interactionController else { return }
        if recognizer.state == .began || recognizer.state == .changed {
            let anchor = recognizer.location(in: self)
            let scale = Double(recognizer.scale)
            if scale.isFinite && scale > 0.01 {
                controller.zoomLive(screenPoint: anchor, factor: scale)
            }
            recognizer.scale = 1.0
        } else if recognizer.state == .ended || recognizer.state == .cancelled {
            controller.flushCameraToStoreImmediately()
        }
    }

    @objc private func handleTwoFingerPan(_ recognizer: UIPanGestureRecognizer) {
        guard let controller = interactionController else { return }
        if recognizer.state == .changed {
            let delta = recognizer.translation(in: self)
            controller.panLive(screenDelta: CGSize(width: delta.x, height: delta.y))
            recognizer.setTranslation(.zero, in: self)
        } else if recognizer.state == .ended || recognizer.state == .cancelled {
            controller.flushCameraToStoreImmediately()
        }
    }

    @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        let loc = recognizer.location(in: self)
        interactionController?.handleDoubleTap(viewPoint: loc)
    }

    @objc private func handleHover(_ recognizer: UIHoverGestureRecognizer) {
        switch recognizer.state {
        case .began, .changed:
            interactionController?.handleHover(viewPoint: recognizer.location(in: self))
        default:
            interactionController?.handleHover(viewPoint: nil)
        }
    }

    @objc func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        interactionController?.onPencilDoubleTap?()
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}

/// Native 120Hz ProMotion Metal canvas (`UIViewRepresentable`) for iOS & iPadOS 17+.
public struct MetalCanvasView: UIViewRepresentable {
    @ObservedObject public var sceneStore: SceneStore
    public var gridMode: CanvasGridMode
    public var isDarkMode: Bool
    public var hiddenElementIDs: Set<String>
    public var isInlineTextEditing: Bool
    public var isAIChatEnabled: Bool
    public var isLassoQuoteActive: Bool
    public var highlightedQuoteRect: CGRect?
    public var applePencilOnlyDrawing: Bool
    public var onViewportSizeChanged: (CGSize) -> Void
    public var onRequestTextEdit: (CGPoint, ExcalidrawElement?) -> Void
    public var onPencilDoubleTap: () -> Void
    public var onCopySelection: () -> Void
    public var onCutSelection: () -> Void
    public var onPasteClipboard: (CGPoint?) -> Void
    public var canPasteClipboard: () -> Bool
    public var onLassoQuoteCompleted: ([CGPoint]) -> Void
    public var onLassoQuoteCancelled: () -> Void
    public var onQuoteSelectionInAI: () -> Void
    public var onStartLassoQuoteMode: () -> Void

    public init(
        sceneStore: SceneStore,
        gridMode: CanvasGridMode = .dots,
        isDarkMode: Bool = false,
        hiddenElementIDs: Set<String> = [],
        isInlineTextEditing: Bool = false,
        isAIChatEnabled: Bool = false,
        isLassoQuoteActive: Bool = false,
        highlightedQuoteRect: CGRect? = nil,
        applePencilOnlyDrawing: Bool = true,
        onViewportSizeChanged: @escaping (CGSize) -> Void = { _ in },
        onRequestTextEdit: @escaping (CGPoint, ExcalidrawElement?) -> Void = { _, _ in },
        onPencilDoubleTap: @escaping () -> Void = {},
        onCopySelection: @escaping () -> Void = {},
        onCutSelection: @escaping () -> Void = {},
        onPasteClipboard: @escaping (CGPoint?) -> Void = { _ in },
        canPasteClipboard: @escaping () -> Bool = { false },
        onLassoQuoteCompleted: @escaping ([CGPoint]) -> Void = { _ in },
        onLassoQuoteCancelled: @escaping () -> Void = {},
        onQuoteSelectionInAI: @escaping () -> Void = {},
        onStartLassoQuoteMode: @escaping () -> Void = {}
    ) {
        self.sceneStore = sceneStore
        self.gridMode = gridMode
        self.isDarkMode = isDarkMode
        self.hiddenElementIDs = hiddenElementIDs
        self.isInlineTextEditing = isInlineTextEditing
        self.isAIChatEnabled = isAIChatEnabled
        self.isLassoQuoteActive = isLassoQuoteActive
        self.highlightedQuoteRect = highlightedQuoteRect
        self.applePencilOnlyDrawing = applePencilOnlyDrawing
        self.onViewportSizeChanged = onViewportSizeChanged
        self.onRequestTextEdit = onRequestTextEdit
        self.onPencilDoubleTap = onPencilDoubleTap
        self.onCopySelection = onCopySelection
        self.onCutSelection = onCutSelection
        self.onPasteClipboard = onPasteClipboard
        self.canPasteClipboard = canPasteClipboard
        self.onLassoQuoteCompleted = onLassoQuoteCompleted
        self.onLassoQuoteCancelled = onLassoQuoteCancelled
        self.onQuoteSelectionInAI = onQuoteSelectionInAI
        self.onStartLassoQuoteMode = onStartLassoQuoteMode
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(sceneStore: sceneStore)
    }

    public func makeUIView(context: Context) -> MTKView {
        let view = InteractiveMetalUIView(frame: .zero, device: context.coordinator.renderer?.device)
        context.coordinator.hostView = view
        if let renderer = context.coordinator.renderer {
            renderer.configure(mtkView: view, preferredFramesPerSecond: 120)
        }
        view.interactionController = context.coordinator.interactionController
        view.applePencilOnlyDrawing = applePencilOnlyDrawing
        view.onViewportSizeChanged = onViewportSizeChanged
        context.coordinator.interactionController.isInlineTextEditing = isInlineTextEditing
        context.coordinator.interactionController.isAIChatEnabled = isAIChatEnabled
        context.coordinator.interactionController.isLassoQuoteActive = isLassoQuoteActive
        context.coordinator.interactionController.highlightedQuoteRect = highlightedQuoteRect
        context.coordinator.interactionController.onRequestTextEdit = onRequestTextEdit
        context.coordinator.interactionController.onPencilDoubleTap = onPencilDoubleTap
        context.coordinator.interactionController.onCopySelection = onCopySelection
        context.coordinator.interactionController.onCutSelection = onCutSelection
        context.coordinator.interactionController.onPasteClipboard = onPasteClipboard
        context.coordinator.interactionController.canPasteClipboard = canPasteClipboard
        context.coordinator.interactionController.onLassoQuoteCompleted = onLassoQuoteCompleted
        context.coordinator.interactionController.onLassoQuoteCancelled = onLassoQuoteCancelled
        context.coordinator.interactionController.onQuoteSelectionInAI = onQuoteSelectionInAI
        context.coordinator.interactionController.onStartLassoQuoteMode = onStartLassoQuoteMode
        context.coordinator.interactionController.syncRendererState(
            gridMode: gridMode,
            isDarkMode: isDarkMode,
            hiddenElementIDs: hiddenElementIDs
        )
        return view
    }

    public func updateUIView(_ uiView: MTKView, context: Context) {
        if let interactive = uiView as? InteractiveMetalUIView {
            interactive.applePencilOnlyDrawing = applePencilOnlyDrawing
            interactive.onViewportSizeChanged = onViewportSizeChanged
        }
        context.coordinator.interactionController.isInlineTextEditing = isInlineTextEditing
        context.coordinator.interactionController.isAIChatEnabled = isAIChatEnabled
        context.coordinator.interactionController.isLassoQuoteActive = isLassoQuoteActive
        context.coordinator.interactionController.highlightedQuoteRect = highlightedQuoteRect
        context.coordinator.interactionController.onRequestTextEdit = onRequestTextEdit
        context.coordinator.interactionController.onPencilDoubleTap = onPencilDoubleTap
        context.coordinator.interactionController.onCopySelection = onCopySelection
        context.coordinator.interactionController.onCutSelection = onCutSelection
        context.coordinator.interactionController.onPasteClipboard = onPasteClipboard
        context.coordinator.interactionController.canPasteClipboard = canPasteClipboard
        context.coordinator.interactionController.onLassoQuoteCompleted = onLassoQuoteCompleted
        context.coordinator.interactionController.onLassoQuoteCancelled = onLassoQuoteCancelled
        context.coordinator.interactionController.onQuoteSelectionInAI = onQuoteSelectionInAI
        context.coordinator.interactionController.onStartLassoQuoteMode = onStartLassoQuoteMode
        context.coordinator.interactionController.syncRendererState(
            gridMode: gridMode,
            isDarkMode: isDarkMode,
            hiddenElementIDs: hiddenElementIDs
        )
    }

    @MainActor
    public final class Coordinator {
        let renderer: MetalCanvasRenderer?
        let interactionController: CanvasInteractionController
        weak var hostView: MTKView?
        nonisolated(unsafe) private var observerTokens: [NSObjectProtocol] = []

        init(sceneStore: SceneStore) {
            let renderer = MetalCanvasRenderer()
            self.renderer = renderer
            self.interactionController = CanvasInteractionController(sceneStore: sceneStore, renderer: renderer)

            let nc = NotificationCenter.default
            observerTokens.append(
                nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak renderer] _ in
                    Task { @MainActor in
                        renderer?.purgeVolatileMemory()
                    }
                }
            )
            observerTokens.append(
                nc.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak renderer] _ in
                    Task { @MainActor in
                        renderer?.purgeVolatileMemory()
                    }
                }
            )
            observerTokens.append(
                nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak renderer] _ in
                    Task { @MainActor in
                        renderer?.requestRedraw()
                    }
                }
            )
        }

        deinit {
            let nc = NotificationCenter.default
            for token in observerTokens {
                nc.removeObserver(token)
            }
        }
    }
}

// MARK: - macOS Metal Canvas Counterpart (AppKit)

#elseif canImport(AppKit)

final class InteractiveMetalNSView: MTKView, NSMenuItemValidation {
    var interactionController: CanvasInteractionController?
    var onViewportSizeChanged: ((CGSize) -> Void)?

    private var trackingAreaRef: NSTrackingArea?
    private var lastReportedSize: CGSize = .zero
    private var isMiddleMousePanning: Bool = false
    private var isHandPanning: Bool = false
    private var lastMiddleMousePoint: CGPoint = .zero
    private var spacebarPreviousTool: ToolType?
    private var lastCursorTool: ToolType?
    private var lastLassoCursorActive: Bool = false

    override var acceptsFirstResponder: Bool { true }

    private func cursorForCurrentTool() -> NSCursor {
        if isMiddleMousePanning || isHandPanning {
            return .closedHand
        }
        if interactionController?.isLassoQuoteActive == true {
            return .crosshair
        }
        guard let tool = interactionController?.sceneStore.activeTool else {
            return .arrow
        }
        switch tool {
        case .select:
            return .arrow
        case .hand:
            return .openHand
        case .text:
            return .iBeam
        case .rectangle, .diamond, .ellipse, .arrow, .line, .freedraw, .eraser:
            return .crosshair
        }
    }

    func refreshCursorIfNeeded(force: Bool = false) {
        let currentTool = interactionController?.sceneStore.activeTool
        let lassoActive = interactionController?.isLassoQuoteActive ?? false
        guard force || currentTool != lastCursorTool || lassoActive != lastLassoCursorActive else { return }
        lastCursorTool = currentTool
        lastLassoCursorActive = lassoActive
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: cursorForCurrentTool())
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            restoreSpacebarToolIfNeeded()
        }
    }

    override func resignFirstResponder() -> Bool {
        restoreSpacebarToolIfNeeded()
        return super.resignFirstResponder()
    }

    override func layout() {
        super.layout()
        if bounds.size != lastReportedSize && bounds.size.width > 0 && bounds.size.height > 0 {
            lastReportedSize = bounds.size
            onViewportSizeChanged?(bounds.size)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    private func flippedPoint(from event: NSEvent) -> CGPoint {
        let pt = convert(event.locationInWindow, from: nil)
        return CGPoint(x: pt.x, y: bounds.height - pt.y)
    }

    private func isEditingTextResponder() -> Bool {
        guard let responder = window?.firstResponder else { return false }
        return responder is NSText || responder is NSTextView || responder is NSTextField
    }

    private func restoreSpacebarToolIfNeeded() {
        guard let previous = spacebarPreviousTool else { return }
        spacebarPreviousTool = nil
        isHandPanning = false
        interactionController?.sceneStore.activeTool = previous
        refreshCursorIfNeeded(force: true)
    }

    private func selectTool(_ tool: ToolType) {
        guard let controller = interactionController else { return }
        controller.sceneStore.activeTool = tool
        if tool != .select {
            controller.sceneStore.clearSelection()
        }
        controller.renderer?.selectedIDs = controller.sceneStore.selectedElementIDs
        refreshCursorIfNeeded(force: true)
    }

    override func selectAll(_ sender: Any?) {
        guard let controller = interactionController else { return }
        controller.sceneStore.selectAll()
        controller.renderer?.selectedIDs = controller.sceneStore.selectedElementIDs
    }

    @objc func copy(_ sender: Any?) {
        interactionController?.performCopy()
    }

    @objc func cut(_ sender: Any?) {
        interactionController?.performCut()
    }

    @objc func paste(_ sender: Any?) {
        interactionController?.performPaste()
    }

    @objc func delete(_ sender: Any?) {
        _ = interactionController?.handleDeleteKey()
    }

    override func deleteBackward(_ sender: Any?) {
        _ = interactionController?.handleDeleteKey()
    }

    override func deleteForward(_ sender: Any?) {
        _ = interactionController?.handleDeleteKey()
    }

    @objc private func contextDuplicate(_ sender: Any?) {
        guard let controller = interactionController else { return }
        _ = controller.sceneStore.duplicateSelectedElements()
        controller.syncSelectionToRenderer()
    }

    @objc private func contextAddLinearBendPoint(_ sender: Any?) {
        guard let controller = interactionController,
              let linear = controller.sceneStore.selectedElements.first,
              (linear.type == .line || linear.type == .arrow) else { return }
        _ = controller.sceneStore.addLinearBendPoint(id: linear.id, curved: true)
        controller.syncSelectionToRenderer()
    }

    @objc private func contextConvertToCurve(_ sender: Any?) {
        guard let controller = interactionController else { return }
        controller.sceneStore.setLinearStyle(ids: controller.sceneStore.selectedElementIDs, style: .curved)
        controller.syncSelectionToRenderer()
    }

    @objc private func contextConvertToSharp(_ sender: Any?) {
        guard let controller = interactionController else { return }
        controller.sceneStore.setLinearStyle(ids: controller.sceneStore.selectedElementIDs, style: .sharp)
        controller.syncSelectionToRenderer()
    }

    @objc private func contextConvertToStraight(_ sender: Any?) {
        guard let controller = interactionController else { return }
        controller.sceneStore.setLinearStyle(ids: controller.sceneStore.selectedElementIDs, style: .straight)
        controller.syncSelectionToRenderer()
    }

    @objc private func contextQuoteSelectionInAI(_ sender: Any?) {
        interactionController?.onQuoteSelectionInAI?()
    }

    @objc private func contextStartLassoQuote(_ sender: Any?) {
        interactionController?.onStartLassoQuoteMode?()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let controller = interactionController else { return nil }
        window?.makeFirstResponder(self)
        let loc = flippedPoint(from: event)
        let scenePt = controller.liveCamera.screenToScene(loc)
        let tolerance = max(8.0 / max(controller.liveCamera.zoom, 0.2), 6.0)

        if let hit = controller.sceneStore.hitTest(at: scenePt, tolerance: tolerance) {
            if !controller.sceneStore.selectedElementIDs.contains(hit.id) {
                controller.sceneStore.selectElement(id: hit.id, additive: false)
                controller.syncSelectionToRenderer()
            }
        }

        let menu = NSMenu(title: "Canvas")
        if !controller.sceneStore.selectedElementIDs.isEmpty {
            let singleSelected = controller.sceneStore.selectedElements.count == 1
                ? controller.sceneStore.selectedElements.first
                : nil

            if let linear = singleSelected, (linear.type == .line || linear.type == .arrow) {
                let isCurved = ElementGeometry.isCurvedLinear(linear)
                let pointCount = linear.packedPoints?.count ?? 2

                let bendItem = NSMenuItem(title: "Add Bend Point", action: #selector(contextAddLinearBendPoint(_:)), keyEquivalent: "")
                bendItem.target = self
                menu.addItem(bendItem)

                if !isCurved {
                    let curveItem = NSMenuItem(title: "Convert to Curve", action: #selector(contextConvertToCurve(_:)), keyEquivalent: "")
                    curveItem.target = self
                    menu.addItem(curveItem)
                } else {
                    let sharpItem = NSMenuItem(title: "Convert to Sharp Polyline", action: #selector(contextConvertToSharp(_:)), keyEquivalent: "")
                    sharpItem.target = self
                    menu.addItem(sharpItem)
                }

                if pointCount > 2 || isCurved {
                    let straightItem = NSMenuItem(title: "Straighten Line", action: #selector(contextConvertToStraight(_:)), keyEquivalent: "")
                    straightItem.target = self
                    menu.addItem(straightItem)
                }
                menu.addItem(.separator())
            }

            let copyItem = NSMenuItem(title: "Copy", action: #selector(copy(_:)), keyEquivalent: "")
            copyItem.target = self
            menu.addItem(copyItem)

            let cutItem = NSMenuItem(title: "Cut", action: #selector(cut(_:)), keyEquivalent: "")
            cutItem.target = self
            menu.addItem(cutItem)

            let dupItem = NSMenuItem(title: "Duplicate", action: #selector(contextDuplicate(_:)), keyEquivalent: "")
            dupItem.target = self
            menu.addItem(dupItem)

            menu.addItem(.separator())

            let deleteItem = NSMenuItem(title: "Delete", action: #selector(delete(_:)), keyEquivalent: "")
            deleteItem.target = self
            menu.addItem(deleteItem)

            if controller.isAIChatEnabled {
                menu.addItem(.separator())
                let quoteItem = NSMenuItem(title: "Quote Selection in AI Chat", action: #selector(contextQuoteSelectionInAI(_:)), keyEquivalent: "")
                quoteItem.target = self
                menu.addItem(quoteItem)
            }
        } else {
            let pasteItem = NSMenuItem(title: "Paste", action: #selector(paste(_:)), keyEquivalent: "")
            pasteItem.target = self
            menu.addItem(pasteItem)

            let selectAllItem = NSMenuItem(title: "Select All", action: #selector(selectAll(_:)), keyEquivalent: "")
            selectAllItem.target = self
            menu.addItem(selectAllItem)

            if controller.isAIChatEnabled {
                menu.addItem(.separator())
                let lassoItem = NSMenuItem(title: "Circle to Quote in AI Chat", action: #selector(contextStartLassoQuote(_:)), keyEquivalent: "")
                lassoItem.target = self
                menu.addItem(lassoItem)
            }
        }
        return menu
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let controller = interactionController else { return false }
        switch menuItem.action {
        case #selector(copy(_:)), #selector(cut(_:)), #selector(delete(_:)), #selector(contextDuplicate(_:)):
            return !controller.sceneStore.selectedElementIDs.isEmpty
        case #selector(paste(_:)):
            return controller.canPasteClipboard?() ?? false
        case #selector(selectAll(_:)):
            return !controller.sceneStore.document.activeElements.isEmpty
        default:
            return true
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let loc = flippedPoint(from: event)
        if event.clickCount == 2 {
            if interactionController?.isCreatingMultiPointLinear == true {
                interactionController?.finishMultiPointLinear(commitTrailingPoint: nil)
                return
            }
            interactionController?.handlePointerCancelled()
            interactionController?.handleDoubleTap(viewPoint: loc)
            return
        }
        let additive = event.modifierFlags.contains(.shift)
        if interactionController?.sceneStore.activeTool == .hand {
            isHandPanning = true
            NSCursor.closedHand.set()
        }
        interactionController?.handlePointerDown(
            viewPoint: loc,
            pressure: Double(max(event.pressure, 0.5)),
            timestamp: event.timestamp,
            additiveSelection: additive
        )
    }

    override func mouseDragged(with event: NSEvent) {
        let loc = flippedPoint(from: event)
        interactionController?.handlePointerMoved(
            viewPoint: loc,
            pressure: Double(max(event.pressure, 0.5)),
            timestamp: event.timestamp
        )
    }

    override func mouseUp(with event: NSEvent) {
        let loc = flippedPoint(from: event)
        interactionController?.handlePointerUp(viewPoint: loc)
        if isHandPanning {
            isHandPanning = false
            refreshCursorIfNeeded(force: true)
        }
    }

    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2 else {
            super.otherMouseDown(with: event)
            return
        }
        window?.makeFirstResponder(self)
        isMiddleMousePanning = true
        lastMiddleMousePoint = flippedPoint(from: event)
        NSCursor.closedHand.push()
    }

    override func otherMouseDragged(with event: NSEvent) {
        guard isMiddleMousePanning, let controller = interactionController else {
            super.otherMouseDragged(with: event)
            return
        }
        let loc = flippedPoint(from: event)
        let delta = CGSize(
            width: loc.x - lastMiddleMousePoint.x,
            height: loc.y - lastMiddleMousePoint.y
        )
        lastMiddleMousePoint = loc
        controller.panLive(screenDelta: delta)
    }

    override func otherMouseUp(with event: NSEvent) {
        guard isMiddleMousePanning, event.buttonNumber == 2 else {
            super.otherMouseUp(with: event)
            return
        }
        isMiddleMousePanning = false
        interactionController?.flushCameraToStoreImmediately()
        NSCursor.pop()
        refreshCursorIfNeeded(force: true)
    }

    override func mouseMoved(with event: NSEvent) {
        interactionController?.handleHover(viewPoint: flippedPoint(from: event))
    }

    override func mouseExited(with event: NSEvent) {
        interactionController?.handleHover(viewPoint: nil)
    }

    override func scrollWheel(with event: NSEvent) {
        guard let controller = interactionController else { return }
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 14.0
        let deltaX = event.scrollingDeltaX * scale
        let deltaY = event.scrollingDeltaY * scale

        if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.option) {
            let factor = exp(Double(deltaY) * 0.01)
            controller.zoomLive(screenPoint: flippedPoint(from: event), factor: factor)
        } else {
            controller.panLive(screenDelta: CGSize(width: deltaX, height: deltaY))
        }
    }

    override func magnify(with event: NSEvent) {
        guard let controller = interactionController else { return }
        let factor = max(0.1, 1.0 + Double(event.magnification))
        controller.zoomLive(screenPoint: flippedPoint(from: event), factor: factor)
    }

    override func keyDown(with event: NSEvent) {
        guard let controller = interactionController, !isEditingTextResponder() else {
            super.keyDown(with: event)
            return
        }

        // Let system / menu shortcuts handle Command, Control, or Option chords.
        let blockingModifiers: NSEvent.ModifierFlags = [.command, .control, .option]
        if !event.modifierFlags.intersection(blockingModifiers).isEmpty {
            super.keyDown(with: event)
            return
        }

        // Spacebar-hold temporary hand-pan (ignoring autorepeat).
        if event.keyCode == 49 || event.charactersIgnoringModifiers == " " {
            if !event.isARepeat && spacebarPreviousTool == nil {
                spacebarPreviousTool = controller.sceneStore.activeTool
                controller.sceneStore.activeTool = .hand
                refreshCursorIfNeeded(force: true)
                NSCursor.openHand.set()
            }
            return
        }

        // Escape cancels Circle-to-Quote lasso, finishes an active multi-point line/arrow, or returns to Select tool.
        if event.keyCode == 53 {
            if controller.isLassoQuoteActive {
                controller.handlePointerCancelled()
                controller.onLassoQuoteCancelled?()
                refreshCursorIfNeeded(force: true)
                return
            }
            if controller.isCreatingMultiPointLinear {
                controller.finishMultiPointLinear(commitTrailingPoint: nil)
                return
            }
            controller.handlePointerCancelled()
            controller.sceneStore.clearSelection()
            controller.sceneStore.activeTool = .select
            controller.syncSelectionToRenderer()
            refreshCursorIfNeeded(force: true)
            return
        }

        // Return (36) / Keypad Enter (76) commits an active multi-point line/arrow, or edits text inside a selected shape.
        if event.keyCode == 36 || event.keyCode == 76 {
            if controller.isCreatingMultiPointLinear {
                controller.finishMultiPointLinear(commitTrailingPoint: nil)
                return
            }
            let selected = controller.sceneStore.selectedElements
            if selected.count == 1, let target = selected.first {
                switch target.type {
                case .rectangle, .diamond, .ellipse, .arrow, .line, .text:
                    controller.flushCameraToStoreImmediately()
                    let box = ElementGeometry.boundingBox(of: target)
                    let center = (target.type == .arrow || target.type == .line)
                        ? Tessellator.polylineMidpoint(of: target)
                        : CGPoint(x: box.midX, y: box.midY)
                    controller.onRequestTextEdit?(center, target)
                    return
                default:
                    break
                }
            }
        }

        // Backspace (51) / Forward Delete (117) deletes focused bend point or selected elements.
        if event.keyCode == 51 || event.keyCode == 117
            || event.charactersIgnoringModifiers == "\u{7F}"
            || event.charactersIgnoringModifiers == "\u{08}"
            || event.charactersIgnoringModifiers == "\u{F728}" {
            _ = controller.handleDeleteKey()
            return
        }

        guard let key = event.charactersIgnoringModifiers?.lowercased(), key.count == 1 else {
            super.keyDown(with: event)
            return
        }

        switch key {
        case "1", "v": selectTool(.select)
        case "h": selectTool(.hand)
        case "2", "r": selectTool(.rectangle)
        case "3", "d": selectTool(.diamond)
        case "4", "o": selectTool(.ellipse)
        case "5", "a": selectTool(.arrow)
        case "6", "l": selectTool(.line)
        case "7", "p": selectTool(.freedraw)
        case "8", "t": selectTool(.text)
        case "0", "e": selectTool(.eraser)
        default:
            super.keyDown(with: event)
        }
    }

    override func keyUp(with event: NSEvent) {
        if (event.keyCode == 49 || event.charactersIgnoringModifiers == " ") && spacebarPreviousTool != nil {
            restoreSpacebarToolIfNeeded()
            return
        }
        super.keyUp(with: event)
    }
}

/// Clean macOS `NSViewRepresentable` `MTKView` wrapper sharing `MetalCanvasRenderer` and
/// `CanvasInteractionController` so `swift build` validates full renderer integration on macOS too.
public struct MetalCanvasView: NSViewRepresentable {
    @ObservedObject public var sceneStore: SceneStore
    public var gridMode: CanvasGridMode
    public var isDarkMode: Bool
    public var hiddenElementIDs: Set<String>
    public var isInlineTextEditing: Bool
    public var isAIChatEnabled: Bool
    public var isLassoQuoteActive: Bool
    public var highlightedQuoteRect: CGRect?
    public var applePencilOnlyDrawing: Bool
    public var onViewportSizeChanged: (CGSize) -> Void
    public var onRequestTextEdit: (CGPoint, ExcalidrawElement?) -> Void
    public var onPencilDoubleTap: () -> Void
    public var onCopySelection: () -> Void
    public var onCutSelection: () -> Void
    public var onPasteClipboard: (CGPoint?) -> Void
    public var canPasteClipboard: () -> Bool
    public var onLassoQuoteCompleted: ([CGPoint]) -> Void
    public var onLassoQuoteCancelled: () -> Void
    public var onQuoteSelectionInAI: () -> Void
    public var onStartLassoQuoteMode: () -> Void

    public init(
        sceneStore: SceneStore,
        gridMode: CanvasGridMode = .dots,
        isDarkMode: Bool = false,
        hiddenElementIDs: Set<String> = [],
        isInlineTextEditing: Bool = false,
        isAIChatEnabled: Bool = false,
        isLassoQuoteActive: Bool = false,
        highlightedQuoteRect: CGRect? = nil,
        applePencilOnlyDrawing: Bool = true,
        onViewportSizeChanged: @escaping (CGSize) -> Void = { _ in },
        onRequestTextEdit: @escaping (CGPoint, ExcalidrawElement?) -> Void = { _, _ in },
        onPencilDoubleTap: @escaping () -> Void = {},
        onCopySelection: @escaping () -> Void = {},
        onCutSelection: @escaping () -> Void = {},
        onPasteClipboard: @escaping (CGPoint?) -> Void = { _ in },
        canPasteClipboard: @escaping () -> Bool = { false },
        onLassoQuoteCompleted: @escaping ([CGPoint]) -> Void = { _ in },
        onLassoQuoteCancelled: @escaping () -> Void = {},
        onQuoteSelectionInAI: @escaping () -> Void = {},
        onStartLassoQuoteMode: @escaping () -> Void = {}
    ) {
        self.sceneStore = sceneStore
        self.gridMode = gridMode
        self.isDarkMode = isDarkMode
        self.hiddenElementIDs = hiddenElementIDs
        self.isInlineTextEditing = isInlineTextEditing
        self.isAIChatEnabled = isAIChatEnabled
        self.isLassoQuoteActive = isLassoQuoteActive
        self.highlightedQuoteRect = highlightedQuoteRect
        self.applePencilOnlyDrawing = applePencilOnlyDrawing
        self.onViewportSizeChanged = onViewportSizeChanged
        self.onRequestTextEdit = onRequestTextEdit
        self.onPencilDoubleTap = onPencilDoubleTap
        self.onCopySelection = onCopySelection
        self.onCutSelection = onCutSelection
        self.onPasteClipboard = onPasteClipboard
        self.canPasteClipboard = canPasteClipboard
        self.onLassoQuoteCompleted = onLassoQuoteCompleted
        self.onLassoQuoteCancelled = onLassoQuoteCancelled
        self.onQuoteSelectionInAI = onQuoteSelectionInAI
        self.onStartLassoQuoteMode = onStartLassoQuoteMode
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(sceneStore: sceneStore)
    }

    public func makeNSView(context: Context) -> MTKView {
        let view = InteractiveMetalNSView(frame: .zero, device: context.coordinator.renderer?.device)
        context.coordinator.hostView = view
        if let renderer = context.coordinator.renderer {
            renderer.configure(mtkView: view, preferredFramesPerSecond: 120)
        }
        view.interactionController = context.coordinator.interactionController
        view.onViewportSizeChanged = onViewportSizeChanged
        context.coordinator.interactionController.isInlineTextEditing = isInlineTextEditing
        context.coordinator.interactionController.isAIChatEnabled = isAIChatEnabled
        context.coordinator.interactionController.isLassoQuoteActive = isLassoQuoteActive
        context.coordinator.interactionController.highlightedQuoteRect = highlightedQuoteRect
        context.coordinator.interactionController.onRequestTextEdit = onRequestTextEdit
        context.coordinator.interactionController.onPencilDoubleTap = onPencilDoubleTap
        context.coordinator.interactionController.onCopySelection = onCopySelection
        context.coordinator.interactionController.onCutSelection = onCutSelection
        context.coordinator.interactionController.onPasteClipboard = onPasteClipboard
        context.coordinator.interactionController.canPasteClipboard = canPasteClipboard
        context.coordinator.interactionController.onLassoQuoteCompleted = onLassoQuoteCompleted
        context.coordinator.interactionController.onLassoQuoteCancelled = onLassoQuoteCancelled
        context.coordinator.interactionController.onQuoteSelectionInAI = onQuoteSelectionInAI
        context.coordinator.interactionController.onStartLassoQuoteMode = onStartLassoQuoteMode
        context.coordinator.interactionController.syncRendererState(
            gridMode: gridMode,
            isDarkMode: isDarkMode,
            hiddenElementIDs: hiddenElementIDs
        )
        return view
    }

    public func updateNSView(_ nsView: MTKView, context: Context) {
        context.coordinator.interactionController.isInlineTextEditing = isInlineTextEditing
        context.coordinator.interactionController.isAIChatEnabled = isAIChatEnabled
        context.coordinator.interactionController.isLassoQuoteActive = isLassoQuoteActive
        context.coordinator.interactionController.highlightedQuoteRect = highlightedQuoteRect
        context.coordinator.interactionController.onRequestTextEdit = onRequestTextEdit
        context.coordinator.interactionController.onPencilDoubleTap = onPencilDoubleTap
        context.coordinator.interactionController.onCopySelection = onCopySelection
        context.coordinator.interactionController.onCutSelection = onCutSelection
        context.coordinator.interactionController.onPasteClipboard = onPasteClipboard
        context.coordinator.interactionController.canPasteClipboard = canPasteClipboard
        context.coordinator.interactionController.onLassoQuoteCompleted = onLassoQuoteCompleted
        context.coordinator.interactionController.onLassoQuoteCancelled = onLassoQuoteCancelled
        context.coordinator.interactionController.onQuoteSelectionInAI = onQuoteSelectionInAI
        context.coordinator.interactionController.onStartLassoQuoteMode = onStartLassoQuoteMode
        context.coordinator.interactionController.syncRendererState(
            gridMode: gridMode,
            isDarkMode: isDarkMode,
            hiddenElementIDs: hiddenElementIDs
        )
        if let interactive = nsView as? InteractiveMetalNSView {
            interactive.onViewportSizeChanged = onViewportSizeChanged
            interactive.refreshCursorIfNeeded()
        }
    }

    @MainActor
    public final class Coordinator {
        let renderer: MetalCanvasRenderer?
        let interactionController: CanvasInteractionController
        weak var hostView: MTKView?
        nonisolated(unsafe) private var observerTokens: [NSObjectProtocol] = []
        nonisolated(unsafe) private var keyMonitorToken: Any?

        private static func isTextInputResponder(_ responder: NSResponder?) -> Bool {
            guard let responder else { return false }
            if responder is NSText || responder is NSTextView || responder is NSTextField || responder is NSSearchField {
                return true
            }
            if let view = responder as? NSView {
                var cursor: NSView? = view
                while let current = cursor {
                    if current is NSText || current is NSTextView || current is NSTextField || current is NSSearchField {
                        return true
                    }
                    cursor = current.superview
                }
            }
            return false
        }

        init(sceneStore: SceneStore) {
            let renderer = MetalCanvasRenderer()
            self.renderer = renderer
            self.interactionController = CanvasInteractionController(sceneStore: sceneStore, renderer: renderer)

            let nc = NotificationCenter.default
            observerTokens.append(
                nc.addObserver(forName: NSApplication.didHideNotification, object: nil, queue: .main) { [weak renderer] _ in
                    Task { @MainActor in
                        renderer?.purgeVolatileMemory()
                    }
                }
            )
            observerTokens.append(
                nc.addObserver(forName: NSApplication.didUnhideNotification, object: nil, queue: .main) { [weak renderer] _ in
                    Task { @MainActor in
                        renderer?.requestRedraw()
                    }
                }
            )
            observerTokens.append(
                nc.addObserver(forName: NSWindow.didMiniaturizeNotification, object: nil, queue: .main) { [weak self] note in
                    let senderID = (note.object as? NSWindow).map(ObjectIdentifier.init)
                    Task { @MainActor [weak self] in
                        guard let self,
                              let win = self.hostView?.window,
                              ObjectIdentifier(win) == senderID else { return }
                        self.renderer?.purgeVolatileMemory()
                    }
                }
            )
            observerTokens.append(
                nc.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: nil, queue: .main) { [weak self] note in
                    let senderID = (note.object as? NSWindow).map(ObjectIdentifier.init)
                    Task { @MainActor [weak self] in
                        guard let self,
                              let win = self.hostView?.window,
                              ObjectIdentifier(win) == senderID else { return }
                        self.renderer?.requestRedraw()
                    }
                }
            )

            // Window-scoped keyboard monitor ensures Backspace / Forward Delete / Cmd+Delete always delete
            // selected canvas elements even after clicking SwiftUI toolbar or inspector controls,
            // while never intercepting text input fields, inline text editing, alerts, or sheets.
            keyMonitorToken = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard Thread.isMainThread else { return event }
                let keyCode = event.keyCode
                let chars = event.charactersIgnoringModifiers
                let modifierRaw = event.modifierFlags.rawValue
                let eventWindowID = event.window.map(ObjectIdentifier.init)

                let consumed: Bool = MainActor.assumeIsolated {
                    guard let self,
                          let view = self.hostView,
                          let window = view.window,
                          ObjectIdentifier(window) == eventWindowID,
                          window.isKeyWindow,
                          window.attachedSheet == nil,
                          NSApp.modalWindow == nil,
                          !self.interactionController.isInlineTextEditing,
                          !Self.isTextInputResponder(window.firstResponder) else {
                        return false
                    }

                    let mods = NSEvent.ModifierFlags(rawValue: modifierRaw)
                    let isDeleteKey = keyCode == 51
                        || keyCode == 117
                        || chars == "\u{7F}"
                        || chars == "\u{08}"
                        || chars == "\u{F728}"

                    if isDeleteKey && mods.intersection([.control, .option]).isEmpty {
                        if self.interactionController.handleDeleteKey() {
                            return true
                        }
                    }

                    if self.interactionController.isLassoQuoteActive && keyCode == 53 {
                        self.interactionController.handlePointerCancelled()
                        self.interactionController.onLassoQuoteCancelled?()
                        return true
                    }

                    if self.interactionController.isCreatingMultiPointLinear,
                       (keyCode == 36 || keyCode == 76 || keyCode == 53) {
                        self.interactionController.finishMultiPointLinear(commitTrailingPoint: nil)
                        return true
                    }

                    return false
                }
                return consumed ? nil : event
            }
        }

        deinit {
            if let keyMonitorToken {
                NSEvent.removeMonitor(keyMonitorToken)
            }
            let nc = NotificationCenter.default
            for token in observerTokens {
                nc.removeObserver(token)
            }
        }
    }
}
#endif
