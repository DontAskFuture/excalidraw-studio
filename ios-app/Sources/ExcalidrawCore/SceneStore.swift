import Foundation
import CoreGraphics
import Combine

// MARK: - ToolType

public enum ToolType: String, CaseIterable, Equatable, Hashable, Identifiable, Sendable {
    case select
    case hand
    case rectangle
    case diamond
    case ellipse
    case arrow
    case line
    case freedraw
    case text
    case eraser

    public var id: String { rawValue }
}

// MARK: - CanvasCamera

/// Infinite-canvas 2D camera matching Excalidraw's coordinate convention:
/// `screen = (scene + scroll) * zoom`
/// `scene  = screen / zoom - scroll`
public struct CanvasCamera: Equatable, Hashable, Codable, Sendable {
    public var scrollX: Double
    public var scrollY: Double
    public var zoom: Double

    public static let minZoom: Double = 0.1
    public static let maxZoom: Double = 10.0

    public init(scrollX: Double = 0, scrollY: Double = 0, zoom: Double = 1.0) {
        self.scrollX = scrollX
        self.scrollY = scrollY
        self.zoom = min(max(zoom, Self.minZoom), Self.maxZoom)
    }

    public func sceneToScreen(_ scenePoint: CGPoint) -> CGPoint {
        CGPoint(
            x: (Double(scenePoint.x) + scrollX) * zoom,
            y: (Double(scenePoint.y) + scrollY) * zoom
        )
    }

    public func screenToScene(_ screenPoint: CGPoint) -> CGPoint {
        CGPoint(
            x: Double(screenPoint.x) / zoom - scrollX,
            y: Double(screenPoint.y) / zoom - scrollY
        )
    }

    public func sceneRect(for viewportSize: CGSize) -> CGRect {
        let topLeft = screenToScene(.zero)
        let bottomRight = screenToScene(CGPoint(x: viewportSize.width, y: viewportSize.height))
        return CGRect(
            x: topLeft.x,
            y: topLeft.y,
            width: bottomRight.x - topLeft.x,
            height: bottomRight.y - topLeft.y
        )
    }

    public mutating func pan(screenDelta: CGSize) {
        scrollX += Double(screenDelta.width) / zoom
        scrollY += Double(screenDelta.height) / zoom
    }

    /// Scales zoom by `factor` while keeping the scene coordinate under `screenPoint` stationary.
    public mutating func zoomAt(
        screenPoint: CGPoint,
        factor: Double,
        minZoom: Double = CanvasCamera.minZoom,
        maxZoom: Double = CanvasCamera.maxZoom
    ) {
        guard factor > 0, factor.isFinite else { return }
        let anchorScene = screenToScene(screenPoint)
        zoom = min(max(zoom * factor, minZoom), maxZoom)
        scrollX = Double(screenPoint.x) / zoom - Double(anchorScene.x)
        scrollY = Double(screenPoint.y) / zoom - Double(anchorScene.y)
    }

    /// Sets zoom to an explicit value while keeping `screenPoint` anchored.
    public mutating func setZoom(
        _ targetZoom: Double,
        around screenPoint: CGPoint,
        minZoom: Double = CanvasCamera.minZoom,
        maxZoom: Double = CanvasCamera.maxZoom
    ) {
        guard targetZoom > 0, targetZoom.isFinite else { return }
        let anchorScene = screenToScene(screenPoint)
        zoom = min(max(targetZoom, minZoom), maxZoom)
        scrollX = Double(screenPoint.x) / zoom - Double(anchorScene.x)
        scrollY = Double(screenPoint.y) / zoom - Double(anchorScene.y)
    }

    /// Fits `bounds` centered inside `viewportSize` with `padding` points of margin.
    public mutating func fit(
        bounds: CGRect,
        viewportSize: CGSize,
        padding: Double = 48.0,
        minZoom: Double = CanvasCamera.minZoom,
        maxZoom: Double = 2.0
    ) {
        guard viewportSize.width > 0, viewportSize.height > 0 else { return }
        if bounds.isNull || bounds.isEmpty {
            zoom = 1.0
            scrollX = Double(viewportSize.width) * 0.5
            scrollY = Double(viewportSize.height) * 0.5
            return
        }
        let availW = max(Double(viewportSize.width) - padding * 2.0, 1.0)
        let availH = max(Double(viewportSize.height) - padding * 2.0, 1.0)
        let scaleX = availW / max(Double(bounds.width), 1.0)
        let scaleY = availH / max(Double(bounds.height), 1.0)
        zoom = min(max(min(scaleX, scaleY), minZoom), maxZoom)
        scrollX = (Double(viewportSize.width) * 0.5) / zoom - Double(bounds.midX)
        scrollY = (Double(viewportSize.height) * 0.5) / zoom - Double(bounds.midY)
    }
}

// MARK: - SceneStore

/// Central reactive canvas state store owning the active `ExcalidrawDocument`,
/// selection, tool state, camera, active drawing styles, and bounded undo/redo history.
@MainActor
public final class SceneStore: ObservableObject {
    @Published public private(set) var document: ExcalidrawDocument
    @Published public var selectedElementIDs: Set<String> = []
    @Published public var activeTool: ToolType = .select
    @Published public var camera: CanvasCamera = CanvasCamera()

    @Published public var activeStrokeColor: String = "#1e1e1e"
    @Published public var activeBackgroundColor: String = "transparent"
    @Published public var activeStrokeWidth: Double = 2.0
    @Published public var activeFillStyle: String = FillStyle.solid.rawValue
    @Published public var activeStrokeStyle: String = StrokeStyle.solid.rawValue
    @Published public var activeRoughness: Double = 1.0
    @Published public var activeOpacity: Double = 100.0
    @Published public var activeFontSize: Double = 20.0

    @Published public private(set) var canUndo: Bool = false
    @Published public private(set) var canRedo: Bool = false
    @Published public var isDirty: Bool = false

    public let maxHistoryCount: Int

    private var undoStack: [ExcalidrawDocument] = []
    private var redoStack: [ExcalidrawDocument] = []
    private var isInInteractiveEdit: Bool = false

    public init(
        document: ExcalidrawDocument = .empty(),
        maxHistoryCount: Int = 100
    ) {
        self.document = document
        self.maxHistoryCount = max(1, maxHistoryCount)
        self.camera = Self.cameraFromAppState(document.appState)
    }

    // MARK: Document Lifecycle

    public func loadDocument(
        _ newDocument: ExcalidrawDocument,
        resetHistory: Bool = true,
        preserveViewport: Bool = false
    ) {
        self.document = newDocument
        if !preserveViewport {
            self.camera = Self.cameraFromAppState(newDocument.appState)
        }
        self.selectedElementIDs = []
        if resetHistory {
            self.undoStack.removeAll()
            self.redoStack.removeAll()
            updateHistoryFlags()
        }
        self.isDirty = false
    }

    /// Applies an externally updated document (e.g. from MCP or another synced tab)
    /// while optionally keeping the local viewport camera and valid selection intact.
    public func applyRemoteDocument(
        _ remote: ExcalidrawDocument,
        preserveViewport: Bool = true
    ) {
        let activeIDs = Set(remote.activeElements.map(\.id))
        self.document = remote
        if !preserveViewport {
            self.camera = Self.cameraFromAppState(remote.appState)
        }
        self.selectedElementIDs = self.selectedElementIDs.intersection(activeIDs)
        self.isDirty = false
    }

    /// Returns a copy of `document` with current `camera` persisted into `appState`.
    public func exportDocumentWithCurrentCamera() -> ExcalidrawDocument {
        var copy = document
        copy.appState.scrollX = camera.scrollX
        copy.appState.scrollY = camera.scrollY
        copy.appState.zoom = AppStateZoom(value: camera.zoom)
        return copy
    }

    public func markSaved() {
        isDirty = false
    }

    // MARK: Undo / Redo

    /// Begins a multi-frame interactive edit (e.g. dragging or resizing) so the entire
    /// gesture collapses into a single undo entry.
    public func beginInteractiveEdit() {
        guard !isInInteractiveEdit else { return }
        pushUndoSnapshot()
        isInInteractiveEdit = true
    }

    public func endInteractiveEdit() {
        isInInteractiveEdit = false
    }

    public func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(document)
        document = previous
        pruneSelectionToActiveElements()
        isDirty = true
        updateHistoryFlags()
    }

    public func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(document)
        if undoStack.count > maxHistoryCount {
            undoStack.removeFirst(undoStack.count - maxHistoryCount)
        }
        document = next
        pruneSelectionToActiveElements()
        isDirty = true
        updateHistoryFlags()
    }

    private func pushUndoSnapshot() {
        undoStack.append(document)
        if undoStack.count > maxHistoryCount {
            undoStack.removeFirst(undoStack.count - maxHistoryCount)
        }
        redoStack.removeAll()
        updateHistoryFlags()
    }

    private func updateHistoryFlags() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
    }

    // MARK: Selection & Hit Testing

    public var selectedElements: [ExcalidrawElement] {
        document.elements.filter { !$0.isDeleted && selectedElementIDs.contains($0.id) }
    }

    public var selectionBounds: CGRect? {
        ElementGeometry.sceneBounds(of: selectedElements)
    }

    public func selectElement(id: String, additive: Bool = false) {
        if additive {
            if selectedElementIDs.contains(id) {
                selectedElementIDs.remove(id)
            } else {
                selectedElementIDs.insert(id)
            }
        } else {
            selectedElementIDs = [id]
        }
    }

    public func selectAll() {
        selectedElementIDs = Set(
            document.activeElements
                .filter { $0.containerId == nil }
                .map(\.id)
        )
    }

    public func clearSelection() {
        selectedElementIDs.removeAll()
    }

    public func selectElements(in sceneRect: CGRect) {
        let normalized = sceneRect.standardized
        var matched: Set<String> = []
        for el in document.activeElements {
            if el.containerId != nil { continue }
            if normalized.intersects(ElementGeometry.rotatedBoundingBox(of: el)) {
                matched.insert(el.id)
            }
        }
        selectedElementIDs = matched
    }

    /// Hit-tests top-most active element at `scenePoint`, resolving bound text labels
    /// to their parent container shape when applicable.
    public func hitTest(at scenePoint: CGPoint, tolerance: Double = 8.0) -> ExcalidrawElement? {
        guard let hit = ElementGeometry.hitTestTopElement(
            at: scenePoint,
            in: document.elements,
            tolerance: tolerance
        ) else {
            return nil
        }
        if let containerId = hit.containerId,
           let container = document.elements.first(where: { $0.id == containerId && !$0.isDeleted }) {
            return container
        }
        return hit
    }

    public func fitToContent(viewportSize: CGSize, padding: Double = 48.0) {
        if let bounds = ElementGeometry.sceneBounds(of: document.elements) {
            camera.fit(bounds: bounds, viewportSize: viewportSize, padding: padding)
        } else {
            camera.fit(bounds: .null, viewportSize: viewportSize, padding: padding)
        }
    }

    // MARK: Element CRUD

    public func addElement(
        _ element: ExcalidrawElement,
        select: Bool = false,
        recordHistory: Bool = true
    ) {
        if recordHistory && !isInInteractiveEdit {
            pushUndoSnapshot()
        }
        document.elements.append(element)
        if select {
            selectedElementIDs = [element.id]
        }
        isDirty = true
    }

    public func addElements(
        _ elements: [ExcalidrawElement],
        select: Bool = false,
        recordHistory: Bool = true
    ) {
        guard !elements.isEmpty else { return }
        if recordHistory && !isInInteractiveEdit {
            pushUndoSnapshot()
        }
        document.elements.append(contentsOf: elements)
        if select {
            selectedElementIDs = Set(elements.filter { $0.containerId == nil }.map(\.id))
        }
        isDirty = true
    }

    public func updateElement(
        _ element: ExcalidrawElement,
        recordHistory: Bool = true
    ) {
        guard let idx = document.elements.firstIndex(where: { $0.id == element.id }) else {
            return
        }
        if recordHistory && !isInInteractiveEdit {
            pushUndoSnapshot()
        }
        var updated = element
        updated.bumpVersion()
        document.elements[idx] = updated
        isDirty = true
    }

    public func mutateElement(
        id: String,
        recordHistory: Bool = true,
        _ transform: (inout ExcalidrawElement) -> Void
    ) {
        guard let idx = document.elements.firstIndex(where: { $0.id == id }) else {
            return
        }
        if recordHistory && !isInInteractiveEdit {
            pushUndoSnapshot()
        }
        transform(&document.elements[idx])
        document.elements[idx].bumpVersion()
        isDirty = true
    }

    /// Moves all elements in `ids` by `(dx, dy)` while keeping bound text labels and
    /// bound arrows smoothly attached to their parent/target shapes.
    public func moveElements(
        ids: Set<String>,
        dx: Double,
        dy: Double,
        recordHistory: Bool = true
    ) {
        guard !ids.isEmpty, (abs(dx) > 1e-9 || abs(dy) > 1e-9) else { return }
        if recordHistory && !isInInteractiveEdit {
            pushUndoSnapshot()
        }

        let nowMs = ExcalidrawElement.currentTimestampMs()

        // Collect directly moved IDs plus any bound text belonging to moved shapes.
        var movedIDs = ids
        for el in document.elements where !el.isDeleted {
            if let cid = el.containerId, ids.contains(cid) {
                movedIDs.insert(el.id)
            }
        }

        // Also translate arrows whose BOTH endpoints are in movedIDs (plus their bound labels).
        var translatedArrowIDs: Set<String> = []
        for el in document.elements where !el.isDeleted && (el.type == .arrow || el.type == .line) {
            if movedIDs.contains(el.id) { continue }
            if let sId = el.startBinding?.elementId,
               let eId = el.endBinding?.elementId,
               movedIDs.contains(sId) && movedIDs.contains(eId) {
                movedIDs.insert(el.id)
                translatedArrowIDs.insert(el.id)
            }
        }
        if !translatedArrowIDs.isEmpty {
            for el in document.elements where !el.isDeleted {
                if let cid = el.containerId, translatedArrowIDs.contains(cid) {
                    movedIDs.insert(el.id)
                }
            }
        }

        // Apply translation to all moved elements.
        for idx in document.elements.indices {
            if movedIDs.contains(document.elements[idx].id) && !document.elements[idx].isDeleted {
                document.elements[idx].x += dx
                document.elements[idx].y += dy
                document.elements[idx].bumpVersion(nowMs: nowMs)
            }
        }

        // Recompute partially bound arrows (only one endpoint moved).
        updateBoundArrows(affectedShapeIDs: movedIDs, nowMs: nowMs)
        isDirty = true
    }

    /// Resizes an element to `newBounds`, keeping bound text centered and bound arrows anchored.
    public func resizeElement(
        id: String,
        newBounds: CGRect,
        recordHistory: Bool = true
    ) {
        guard let idx = document.elements.firstIndex(where: { $0.id == id && !$0.isDeleted }) else {
            return
        }
        if recordHistory && !isInInteractiveEdit {
            pushUndoSnapshot()
        }
        let nowMs = ExcalidrawElement.currentTimestampMs()
        let normalized = newBounds.standardized
        let oldBox = ElementGeometry.boundingBox(of: document.elements[idx])

        if var points = document.elements[idx].points, !points.isEmpty {
            let oldW = max(Double(oldBox.width), 1.0)
            let oldH = max(Double(oldBox.height), 1.0)
            let scaleX = max(Double(normalized.width), 1.0) / oldW
            let scaleY = max(Double(normalized.height), 1.0) / oldH
            let originX = Double(oldBox.minX)
            let originY = Double(oldBox.minY)
            points = points.map { pair in
                guard pair.count >= 2 else { return pair }
                let absX = document.elements[idx].x + pair[0]
                let absY = document.elements[idx].y + pair[1]
                return [(absX - originX) * scaleX, (absY - originY) * scaleY]
            }
            document.elements[idx].x = Double(normalized.minX)
            document.elements[idx].y = Double(normalized.minY)
            document.elements[idx].width = Double(normalized.width)
            document.elements[idx].height = Double(normalized.height)
            document.elements[idx].points = points
        } else {
            document.elements[idx].x = Double(normalized.minX)
            document.elements[idx].y = Double(normalized.minY)
            document.elements[idx].width = max(Double(normalized.width), 4.0)
            document.elements[idx].height = max(Double(normalized.height), 4.0)
        }
        document.elements[idx].bumpVersion(nowMs: nowMs)

        // Recenter any bound text inside the resized shape.
        for tIdx in document.elements.indices {
            if !document.elements[tIdx].isDeleted && document.elements[tIdx].containerId == id {
                let tw = document.elements[tIdx].width
                let th = document.elements[tIdx].height
                document.elements[tIdx].x = Double(normalized.midX) - tw * 0.5
                document.elements[tIdx].y = Double(normalized.midY) - th * 0.5
                document.elements[tIdx].bumpVersion(nowMs: nowMs)
            }
        }

        updateBoundArrows(affectedShapeIDs: [id], nowMs: nowMs)
        isDirty = true
    }

    /// Soft-deletes elements in `ids` (plus any bound text labels inside deleted containers)
    /// and cleans up dangling bindings on surviving shapes and arrows.
    public func deleteElements(
        ids: Set<String>,
        recordHistory: Bool = true
    ) {
        guard !ids.isEmpty else { return }
        let existingActive = Set(document.activeElements.map(\.id))
        let targets = ids.intersection(existingActive)
        guard !targets.isEmpty else { return }

        if recordHistory && !isInInteractiveEdit {
            pushUndoSnapshot()
        }
        let nowMs = ExcalidrawElement.currentTimestampMs()

        var toDelete = targets
        for el in document.elements where !el.isDeleted {
            if let cid = el.containerId, targets.contains(cid) {
                toDelete.insert(el.id)
            }
        }

        for idx in document.elements.indices {
            let id = document.elements[idx].id
            if toDelete.contains(id) {
                document.elements[idx].isDeleted = true
                document.elements[idx].bumpVersion(nowMs: nowMs)
            } else if !document.elements[idx].isDeleted {
                var changed = false
                if var bound = document.elements[idx].boundElements {
                    let filtered = bound.filter { !toDelete.contains($0.id) }
                    if filtered.count != bound.count {
                        bound = filtered
                        document.elements[idx].boundElements = bound
                        changed = true
                    }
                }
                if let sb = document.elements[idx].startBinding, toDelete.contains(sb.elementId) {
                    document.elements[idx].startBinding = nil
                    changed = true
                }
                if let eb = document.elements[idx].endBinding, toDelete.contains(eb.elementId) {
                    document.elements[idx].endBinding = nil
                    changed = true
                }
                if changed {
                    document.elements[idx].bumpVersion(nowMs: nowMs)
                }
            }
        }

        selectedElementIDs.subtract(toDelete)
        isDirty = true
    }

    @discardableResult
    public func duplicateSelectedElements(offset: CGVector = CGVector(dx: 20, dy: 20)) -> [ExcalidrawElement] {
        let originals = selectedElements
        guard !originals.isEmpty else { return [] }

        pushUndoSnapshot()
        let nowMs = ExcalidrawElement.currentTimestampMs()

        // Include bound text elements of selected containers.
        let selectedSet = Set(originals.map(\.id))
        var toClone = originals
        for el in document.activeElements {
            if let cid = el.containerId, selectedSet.contains(cid), !selectedSet.contains(el.id) {
                toClone.append(el)
            }
        }

        var idMap: [String: String] = [:]
        for el in toClone {
            idMap[el.id] = UUID().uuidString
        }

        var clones: [ExcalidrawElement] = []
        clones.reserveCapacity(toClone.count)
        for orig in toClone {
            var copy = orig
            copy.id = idMap[orig.id] ?? UUID().uuidString
            copy.x += Double(offset.dx)
            copy.y += Double(offset.dy)
            copy.seed = ExcalidrawElement.randomSeed()
            copy.version = 1
            copy.versionNonce = (copy.seed &+ 17) & 0x7FFF_FFFF
            copy.updated = nowMs
            if let cid = copy.containerId {
                copy.containerId = idMap[cid]
            }
            if let bound = copy.boundElements {
                copy.boundElements = bound.compactMap { item in
                    guard let mapped = idMap[item.id] else { return nil }
                    return BoundElement(id: mapped, type: item.type)
                }
            }
            if var sb = copy.startBinding {
                if let mapped = idMap[sb.elementId] {
                    sb.elementId = mapped
                    copy.startBinding = sb
                } else {
                    copy.startBinding = nil
                }
            }
            if var eb = copy.endBinding {
                if let mapped = idMap[eb.elementId] {
                    eb.elementId = mapped
                    copy.endBinding = eb
                } else {
                    copy.endBinding = nil
                }
            }
            clones.append(copy)
        }

        document.elements.append(contentsOf: clones)
        selectedElementIDs = Set(clones.filter { $0.containerId == nil }.map(\.id))
        isDirty = true
        return clones
    }

    public func updateStyleOfSelectedElements(
        strokeColor: String? = nil,
        backgroundColor: String? = nil,
        strokeWidth: Double? = nil,
        fillStyle: String? = nil,
        strokeStyle: String? = nil,
        roughness: Double? = nil,
        opacity: Double? = nil,
        fontSize: Double? = nil
    ) {
        if let strokeColor { activeStrokeColor = strokeColor }
        if let backgroundColor { activeBackgroundColor = backgroundColor }
        if let strokeWidth { activeStrokeWidth = strokeWidth }
        if let fillStyle { activeFillStyle = fillStyle }
        if let strokeStyle { activeStrokeStyle = strokeStyle }
        if let roughness { activeRoughness = roughness }
        if let opacity { activeOpacity = opacity }
        if let fontSize { activeFontSize = fontSize }

        guard !selectedElementIDs.isEmpty else { return }
        pushUndoSnapshot()
        let nowMs = ExcalidrawElement.currentTimestampMs()

        for idx in document.elements.indices {
            let el = document.elements[idx]
            guard !el.isDeleted else { continue }
            let isSelected = selectedElementIDs.contains(el.id)
            let isBoundLabelOfSelected = el.containerId.map { selectedElementIDs.contains($0) } ?? false
            guard isSelected || isBoundLabelOfSelected else { continue }

            if let strokeColor { document.elements[idx].strokeColor = strokeColor }
            if isSelected {
                if let backgroundColor { document.elements[idx].backgroundColor = backgroundColor }
                if let strokeWidth { document.elements[idx].strokeWidth = strokeWidth }
                if let fillStyle { document.elements[idx].fillStyle = fillStyle }
                if let strokeStyle { document.elements[idx].strokeStyle = strokeStyle }
                if let roughness { document.elements[idx].roughness = roughness }
                if let opacity { document.elements[idx].opacity = opacity }
            }
            if let fontSize, el.type == .text {
                document.elements[idx].fontSize = fontSize
                let text = el.text ?? ""
                let size = ExcalidrawElement.estimateTextSize(
                    text: text,
                    fontSize: fontSize,
                    lineHeight: el.lineHeight ?? 1.25
                )
                document.elements[idx].width = Double(size.width)
                document.elements[idx].height = Double(size.height)
            }
            document.elements[idx].bumpVersion(nowMs: nowMs)
        }
        isDirty = true
    }

    public func setViewBackgroundColor(_ hex: String, recordHistory: Bool = true) {
        if recordHistory && !isInInteractiveEdit {
            pushUndoSnapshot()
        }
        document.appState.viewBackgroundColor = hex
        isDirty = true
    }

    // MARK: Internal Binding Helpers

    private func updateBoundArrows(affectedShapeIDs: Set<String>, nowMs: Int64) {
        var shapesByID: [String: ExcalidrawElement] = [:]
        for el in document.elements where !el.isDeleted {
            shapesByID[el.id] = el
        }

        for idx in document.elements.indices {
            let el = document.elements[idx]
            guard !el.isDeleted, (el.type == .arrow || el.type == .line) else { continue }
            let startTargetID = el.startBinding?.elementId
            let endTargetID = el.endBinding?.elementId
            let touchesStart = startTargetID.map { affectedShapeIDs.contains($0) } ?? false
            let touchesEnd = endTargetID.map { affectedShapeIDs.contains($0) } ?? false
            guard touchesStart || touchesEnd else { continue }
            // Skip if both endpoints were already translated as a unit with the arrow itself.
            if affectedShapeIDs.contains(el.id) { continue }

            let rawPts = el.points ?? [[0, 0], [el.width, el.height]]
            guard rawPts.count >= 2, rawPts[0].count >= 2, rawPts[rawPts.count - 1].count >= 2 else {
                continue
            }

            var absPts = rawPts.compactMap { pair -> CGPoint? in
                guard pair.count >= 2 else { return nil }
                return CGPoint(x: el.x + pair[0], y: el.y + pair[1])
            }
            guard absPts.count >= 2 else { continue }

            let startShape = startTargetID.flatMap { shapesByID[$0] }
            let endShape = endTargetID.flatMap { shapesByID[$0] }

            if let sShape = startShape {
                let targetPt: CGPoint
                if let eShape = endShape {
                    let eBox = ElementGeometry.boundingBox(of: eShape)
                    targetPt = CGPoint(x: eBox.midX, y: eBox.midY)
                } else {
                    targetPt = absPts[absPts.count - 1]
                }
                let gap = el.startBinding?.gap ?? 6.0
                absPts[0] = ElementGeometry.anchorPoint(for: sShape, toward: targetPt, gap: gap)
            }

            if let eShape = endShape {
                let targetPt: CGPoint
                if let sShape = startShape {
                    let sBox = ElementGeometry.boundingBox(of: sShape)
                    targetPt = CGPoint(x: sBox.midX, y: sBox.midY)
                } else {
                    targetPt = absPts[0]
                }
                let gap = el.endBinding?.gap ?? 6.0
                absPts[absPts.count - 1] = ElementGeometry.anchorPoint(for: eShape, toward: targetPt, gap: gap)
            }

            let newOrigin = absPts[0]
            let newRelPts = absPts.map { [Double($0.x - newOrigin.x), Double($0.y - newOrigin.y)] }
            var minX = Double.infinity, minY = Double.infinity
            var maxX = -Double.infinity, maxY = -Double.infinity
            for pt in newRelPts {
                minX = min(minX, pt[0]); maxX = max(maxX, pt[0])
                minY = min(minY, pt[1]); maxY = max(maxY, pt[1])
            }

            document.elements[idx].x = Double(newOrigin.x)
            document.elements[idx].y = Double(newOrigin.y)
            document.elements[idx].points = newRelPts
            document.elements[idx].width = max(maxX - minX, 1.0)
            document.elements[idx].height = maxY - minY
            document.elements[idx].bumpVersion(nowMs: nowMs)

            // Recenter any bound arrow label text at the arrow's new midpoint.
            let midX = Double(absPts[0].x + absPts[absPts.count - 1].x) * 0.5
            let midY = Double(absPts[0].y + absPts[absPts.count - 1].y) * 0.5
            let arrowID = el.id
            for lblIdx in document.elements.indices {
                if !document.elements[lblIdx].isDeleted && document.elements[lblIdx].containerId == arrowID {
                    document.elements[lblIdx].x = midX - document.elements[lblIdx].width * 0.5
                    document.elements[lblIdx].y = midY - document.elements[lblIdx].height * 0.5
                    document.elements[lblIdx].bumpVersion(nowMs: nowMs)
                }
            }
        }
    }

    private func pruneSelectionToActiveElements() {
        let active = Set(document.activeElements.map(\.id))
        selectedElementIDs = selectedElementIDs.intersection(active)
    }

    private static func cameraFromAppState(_ appState: ExcalidrawAppState) -> CanvasCamera {
        CanvasCamera(
            scrollX: appState.scrollX ?? 0,
            scrollY: appState.scrollY ?? 0,
            zoom: appState.zoom?.value ?? 1.0
        )
    }
}
