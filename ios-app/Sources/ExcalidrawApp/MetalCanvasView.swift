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
        case resizing(elementID: String, handle: SelectionHandleKind, initialBounds: CGRect, currentBounds: CGRect)
        case rotating(elementID: String, center: CGPoint, startPointerAngle: Double, initialElementAngle: Double, currentAngle: Double)
        case creatingShape(tool: ToolType, startScenePoint: CGPoint, startBindingID: String?)
        case marquee(startScenePoint: CGPoint)
        case erasing
        case drawingFreehand(points: [FreehandPoint])
    }

    unowned let sceneStore: SceneStore
    weak var renderer: MetalCanvasRenderer?
    var onRequestTextEdit: ((CGPoint, ExcalidrawElement?) -> Void)?
    var onPencilDoubleTap: (() -> Void)?
    var onCopySelection: (() -> Void)?
    var onCutSelection: (() -> Void)?
    var onPasteClipboard: ((CGPoint?) -> Void)?
    var canPasteClipboard: (() -> Bool)?

    private(set) var lastHoverScenePoint: CGPoint?
    private var lastHoverAtCopy: CGPoint?

    private var mode: Mode = .idle
    private var draftElement: ExcalidrawElement?
    private var marqueeRect: CGRect?
    private var hiddenElementIDs: Set<String> = []
    private var activeDragElementIDs: Set<String> = []
    private var activeDragOffset: SIMD2<Float> = .zero
    private var transientOverrides: [String: ExcalidrawElement] = [:]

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

    func syncRendererState(gridMode: CanvasGridMode, hiddenElementIDs: Set<String> = []) {
        self.hiddenElementIDs = hiddenElementIDs
        if sceneStore.camera != lastSyncedStoreCamera {
            cameraFlushWorkItem?.cancel()
            liveCamera = sceneStore.camera
            lastSyncedStoreCamera = sceneStore.camera
        }
        renderer?.gridMode = gridMode
        renderer?.activeDragElementIDs = activeDragElementIDs
        renderer?.activeDragOffset = activeDragOffset
        renderer?.transientOverrides = transientOverrides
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

    private var isPointerGestureActive: Bool {
        if case .idle = mode { return false }
        return true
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

        switch sceneStore.activeTool {
        case .hand:
            mode = .panning(lastViewPoint: viewPoint)

        case .select:
            // 1. Check resize & rotation handles on active single selection first.
            if sceneStore.selectedElementIDs.count == 1,
               let selected = sceneStore.selectedElements.first,
               let hitHandle = hitTestHandle(at: scenePoint, for: selected, zoom: Float(camera.zoom)) {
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
                if !additiveSelection && !sceneStore.selectedElementIDs.isEmpty {
                    sceneStore.clearSelection()
                }
                marqueeRect = CGRect(origin: scenePoint, size: .zero)
                mode = .marquee(startScenePoint: scenePoint)
            }

        case .rectangle, .diamond, .ellipse, .arrow, .line:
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
            }
            draftElement = nil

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
        flushCameraToStoreImmediately()
        let scenePoint = liveCamera.screenToScene(viewPoint)
        let tolerance = max(10.0 / max(liveCamera.zoom, 0.2), 6.0)
        let hit = sceneStore.hitTest(at: scenePoint, tolerance: tolerance)
        onRequestTextEdit?(scenePoint, hit)
    }

    func handleHover(viewPoint: CGPoint?) {
        guard let viewPoint else {
            lastHoverScenePoint = nil
            renderer?.hoverCursorScenePoint = nil
            return
        }
        let scenePt = liveCamera.screenToScene(viewPoint)
        lastHoverScenePoint = scenePt
        renderer?.hoverCursorScenePoint = scenePt
        switch sceneStore.activeTool {
        case .eraser:
            renderer?.hoverCursorRadius = 11.0
        case .freedraw:
            renderer?.hoverCursorRadius = Float(max(3.0, sceneStore.activeStrokeWidth * 1.5))
        default:
            renderer?.hoverCursorRadius = 5.5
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
        endBindingID: String?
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
        // so the user can immediately drag, resize, press Return, or double-click to label it.
        sceneStore.activeTool = .select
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
                opacity: opacity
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
                endBinding: endBind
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

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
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
    public var hiddenElementIDs: Set<String>
    public var applePencilOnlyDrawing: Bool
    public var onViewportSizeChanged: (CGSize) -> Void
    public var onRequestTextEdit: (CGPoint, ExcalidrawElement?) -> Void
    public var onPencilDoubleTap: () -> Void
    public var onCopySelection: () -> Void
    public var onCutSelection: () -> Void
    public var onPasteClipboard: (CGPoint?) -> Void
    public var canPasteClipboard: () -> Bool

    public init(
        sceneStore: SceneStore,
        gridMode: CanvasGridMode = .dots,
        hiddenElementIDs: Set<String> = [],
        applePencilOnlyDrawing: Bool = true,
        onViewportSizeChanged: @escaping (CGSize) -> Void = { _ in },
        onRequestTextEdit: @escaping (CGPoint, ExcalidrawElement?) -> Void = { _, _ in },
        onPencilDoubleTap: @escaping () -> Void = {},
        onCopySelection: @escaping () -> Void = {},
        onCutSelection: @escaping () -> Void = {},
        onPasteClipboard: @escaping (CGPoint?) -> Void = { _ in },
        canPasteClipboard: @escaping () -> Bool = { false }
    ) {
        self.sceneStore = sceneStore
        self.gridMode = gridMode
        self.hiddenElementIDs = hiddenElementIDs
        self.applePencilOnlyDrawing = applePencilOnlyDrawing
        self.onViewportSizeChanged = onViewportSizeChanged
        self.onRequestTextEdit = onRequestTextEdit
        self.onPencilDoubleTap = onPencilDoubleTap
        self.onCopySelection = onCopySelection
        self.onCutSelection = onCutSelection
        self.onPasteClipboard = onPasteClipboard
        self.canPasteClipboard = canPasteClipboard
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
        context.coordinator.interactionController.onRequestTextEdit = onRequestTextEdit
        context.coordinator.interactionController.onPencilDoubleTap = onPencilDoubleTap
        context.coordinator.interactionController.onCopySelection = onCopySelection
        context.coordinator.interactionController.onCutSelection = onCutSelection
        context.coordinator.interactionController.onPasteClipboard = onPasteClipboard
        context.coordinator.interactionController.canPasteClipboard = canPasteClipboard
        context.coordinator.interactionController.syncRendererState(
            gridMode: gridMode,
            hiddenElementIDs: hiddenElementIDs
        )
        return view
    }

    public func updateUIView(_ uiView: MTKView, context: Context) {
        if let interactive = uiView as? InteractiveMetalUIView {
            interactive.applePencilOnlyDrawing = applePencilOnlyDrawing
            interactive.onViewportSizeChanged = onViewportSizeChanged
        }
        context.coordinator.interactionController.onRequestTextEdit = onRequestTextEdit
        context.coordinator.interactionController.onPencilDoubleTap = onPencilDoubleTap
        context.coordinator.interactionController.onCopySelection = onCopySelection
        context.coordinator.interactionController.onCutSelection = onCutSelection
        context.coordinator.interactionController.onPasteClipboard = onPasteClipboard
        context.coordinator.interactionController.canPasteClipboard = canPasteClipboard
        context.coordinator.interactionController.syncRendererState(
            gridMode: gridMode,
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
    private var lastMiddleMousePoint: CGPoint = .zero
    private var spacebarPreviousTool: ToolType?

    override var acceptsFirstResponder: Bool { true }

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
        interactionController?.sceneStore.activeTool = previous
        NSCursor.arrow.set()
    }

    private func selectTool(_ tool: ToolType) {
        guard let controller = interactionController else { return }
        controller.sceneStore.activeTool = tool
        if tool != .select {
            controller.sceneStore.clearSelection()
        }
        controller.renderer?.selectedIDs = controller.sceneStore.selectedElementIDs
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
        guard let controller = interactionController, !controller.sceneStore.selectedElementIDs.isEmpty else { return }
        controller.sceneStore.deleteElements(ids: controller.sceneStore.selectedElementIDs)
        controller.renderer?.updateScene(
            document: controller.sceneStore.document,
            camera: controller.liveCamera,
            selectedIDs: controller.sceneStore.selectedElementIDs,
            spatialIndex: controller.sceneStore.spatialIndex,
            documentRevision: controller.sceneStore.documentRevision
        )
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let controller = interactionController else { return false }
        switch menuItem.action {
        case #selector(copy(_:)), #selector(cut(_:)), #selector(delete(_:)):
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
            interactionController?.handlePointerCancelled()
            interactionController?.handleDoubleTap(viewPoint: loc)
            return
        }
        let additive = event.modifierFlags.contains(.shift)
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
                NSCursor.openHand.set()
            }
            return
        }

        // Escape clears selection, cancels any active interaction, and returns to Select tool.
        if event.keyCode == 53 {
            controller.handlePointerCancelled()
            controller.sceneStore.clearSelection()
            controller.sceneStore.activeTool = .select
            controller.renderer?.selectedIDs = []
            return
        }

        // Return (36) / Keypad Enter (76) edits text inside a selected shape or text element (like web Excalidraw).
        if event.keyCode == 36 || event.keyCode == 76 {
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

        // Backspace (51) / Forward Delete (117) deletes selected elements.
        if event.keyCode == 51 || event.keyCode == 117 {
            if !controller.sceneStore.selectedElementIDs.isEmpty {
                controller.sceneStore.deleteElements(ids: controller.sceneStore.selectedElementIDs)
                controller.renderer?.updateScene(
                    document: controller.sceneStore.document,
                    camera: controller.sceneStore.camera,
                    selectedIDs: controller.sceneStore.selectedElementIDs,
                    spatialIndex: controller.sceneStore.spatialIndex,
                    documentRevision: controller.sceneStore.documentRevision
                )
            }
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
    public var hiddenElementIDs: Set<String>
    public var applePencilOnlyDrawing: Bool
    public var onViewportSizeChanged: (CGSize) -> Void
    public var onRequestTextEdit: (CGPoint, ExcalidrawElement?) -> Void
    public var onPencilDoubleTap: () -> Void
    public var onCopySelection: () -> Void
    public var onCutSelection: () -> Void
    public var onPasteClipboard: (CGPoint?) -> Void
    public var canPasteClipboard: () -> Bool

    public init(
        sceneStore: SceneStore,
        gridMode: CanvasGridMode = .dots,
        hiddenElementIDs: Set<String> = [],
        applePencilOnlyDrawing: Bool = true,
        onViewportSizeChanged: @escaping (CGSize) -> Void = { _ in },
        onRequestTextEdit: @escaping (CGPoint, ExcalidrawElement?) -> Void = { _, _ in },
        onPencilDoubleTap: @escaping () -> Void = {},
        onCopySelection: @escaping () -> Void = {},
        onCutSelection: @escaping () -> Void = {},
        onPasteClipboard: @escaping (CGPoint?) -> Void = { _ in },
        canPasteClipboard: @escaping () -> Bool = { false }
    ) {
        self.sceneStore = sceneStore
        self.gridMode = gridMode
        self.hiddenElementIDs = hiddenElementIDs
        self.applePencilOnlyDrawing = applePencilOnlyDrawing
        self.onViewportSizeChanged = onViewportSizeChanged
        self.onRequestTextEdit = onRequestTextEdit
        self.onPencilDoubleTap = onPencilDoubleTap
        self.onCopySelection = onCopySelection
        self.onCutSelection = onCutSelection
        self.onPasteClipboard = onPasteClipboard
        self.canPasteClipboard = canPasteClipboard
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
        context.coordinator.interactionController.onRequestTextEdit = onRequestTextEdit
        context.coordinator.interactionController.onPencilDoubleTap = onPencilDoubleTap
        context.coordinator.interactionController.onCopySelection = onCopySelection
        context.coordinator.interactionController.onCutSelection = onCutSelection
        context.coordinator.interactionController.onPasteClipboard = onPasteClipboard
        context.coordinator.interactionController.canPasteClipboard = canPasteClipboard
        context.coordinator.interactionController.syncRendererState(
            gridMode: gridMode,
            hiddenElementIDs: hiddenElementIDs
        )
        return view
    }

    public func updateNSView(_ nsView: MTKView, context: Context) {
        if let interactive = nsView as? InteractiveMetalNSView {
            interactive.onViewportSizeChanged = onViewportSizeChanged
        }
        context.coordinator.interactionController.onRequestTextEdit = onRequestTextEdit
        context.coordinator.interactionController.onPencilDoubleTap = onPencilDoubleTap
        context.coordinator.interactionController.onCopySelection = onCopySelection
        context.coordinator.interactionController.onCutSelection = onCutSelection
        context.coordinator.interactionController.onPasteClipboard = onPasteClipboard
        context.coordinator.interactionController.canPasteClipboard = canPasteClipboard
        context.coordinator.interactionController.syncRendererState(
            gridMode: gridMode,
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
        }

        deinit {
            let nc = NotificationCenter.default
            for token in observerTokens {
                nc.removeObserver(token)
            }
        }
    }
}
#endif
