import Foundation
import CoreGraphics
import Combine
import simd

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

// MARK: - ExcalidrawClipboardPayload

/// Portable Excalidraw clipboard payload compatible with web Excalidraw (`excalidraw/clipboard`).
public struct ExcalidrawClipboardPayload: Codable, Equatable, Sendable {
    public var type: String
    public var elements: [ExcalidrawElement]
    public var files: [String: ExcalidrawBinaryFile]?

    public init(
        type: String = "excalidraw/clipboard",
        elements: [ExcalidrawElement],
        files: [String: ExcalidrawBinaryFile]? = nil
    ) {
        self.type = type
        self.elements = elements
        self.files = files
    }
}

// MARK: - SceneStore

/// Central reactive canvas state store owning the active `ExcalidrawDocument`,
/// selection, tool state, camera, active drawing styles, and bounded undo/redo history.
@MainActor
public final class SceneStore: ObservableObject {
    @Published public private(set) var document: ExcalidrawDocument {
        didSet {
            documentRevision &+= 1
            cachedSpatialIndex = nil
            internFilesIntoAssetPool(document.files)
        }
    }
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
    public private(set) var documentRevision: UInt64 = 0

    /// Compact element-level undo/redo delta storing ONLY modified/removed elements per step,
    /// avoiding 100 full `[ExcalidrawElement]` array & base64 `files` copies in memory.
    private struct HistoryPatch {
        let restoredElements: [String: ExcalidrawElement]
        let restoredOrder: [String]?
        let restoredAppState: ExcalidrawAppState?
        let restoredFileIDs: Set<String>?

        var storedElementCount: Int { restoredElements.count }
    }

    private var undoPatches: [HistoryPatch] = []
    private var redoPatches: [HistoryPatch] = []
    /// Holds at most 1 pre-mutation snapshot (without binary `files`) until the next edit or `undo()` compacts it.
    private var uncompactedSnapshot: ExcalidrawDocument?
    private var uncompactedFileIDs: Set<String>?
    /// Deduplicated binary asset pool shared across live document and undo/redo history.
    private var assetPool: [String: ExcalidrawBinaryFile] = [:]
    private var isInInteractiveEdit: Bool = false
    private var cachedSpatialIndex: SpatialElementIndex?

    /// Total `ExcalidrawElement` copies retained across the compacted undo & redo stacks (telemetry for memory tests).
    public var undoHistoryStoredElementCount: Int {
        compactPendingUndoSnapshotIfNeeded()
        return undoPatches.reduce(0) { $0 + $1.storedElementCount }
            + redoPatches.reduce(0) { $0 + $1.storedElementCount }
    }

    /// Cached uniform spatial grid + `activeElements` + `elementsByID` for the current `documentRevision`.
    public var spatialIndex: SpatialElementIndex {
        if let cachedSpatialIndex {
            return cachedSpatialIndex
        }
        let built = SpatialElementIndex(elements: document.elements)
        cachedSpatialIndex = built
        return built
    }

    public init(
        document: ExcalidrawDocument = .empty(),
        maxHistoryCount: Int = 100
    ) {
        self.document = document
        self.maxHistoryCount = max(1, maxHistoryCount)
        self.camera = Self.cameraFromAppState(document.appState)
        internFilesIntoAssetPool(document.files)
    }

    // MARK: Document Lifecycle

    public func loadDocument(
        _ newDocument: ExcalidrawDocument,
        resetHistory: Bool = true,
        preserveViewport: Bool = false
    ) {
        if !resetHistory {
            pushUndoSnapshot()
        }
        self.document = newDocument
        if !preserveViewport {
            self.camera = Self.cameraFromAppState(newDocument.appState)
        }
        self.selectedElementIDs = []
        if resetHistory {
            self.undoPatches.removeAll()
            self.redoPatches.removeAll()
            self.uncompactedSnapshot = nil
            self.uncompactedFileIDs = nil
            self.assetPool = newDocument.files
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

    // MARK: Undo / Redo (Element-Level Diffs)

    private func internFilesIntoAssetPool(_ files: [String: ExcalidrawBinaryFile]) {
        guard !files.isEmpty else { return }
        for (id, file) in files where assetPool[id] == nil {
            assetPool[id] = file
        }
    }

    private func compactPendingUndoSnapshotIfNeeded() {
        guard var base = uncompactedSnapshot else { return }
        if let fileIDs = uncompactedFileIDs {
            var restoredFiles: [String: ExcalidrawBinaryFile] = [:]
            restoredFiles.reserveCapacity(fileIDs.count)
            for id in fileIDs {
                if let f = assetPool[id] {
                    restoredFiles[id] = f
                }
            }
            base.files = restoredFiles
        }
        uncompactedSnapshot = nil
        uncompactedFileIDs = nil

        let patch = Self.makePatch(restoring: base, from: document)
        undoPatches.append(patch)
        if undoPatches.count > maxHistoryCount {
            undoPatches.removeFirst(undoPatches.count - maxHistoryCount)
        }
    }

    private static func makePatch(
        restoring target: ExcalidrawDocument,
        from current: ExcalidrawDocument
    ) -> HistoryPatch {
        var currentByID: [String: ExcalidrawElement] = [:]
        currentByID.reserveCapacity(current.elements.count)
        var currentIDs: [String] = []
        currentIDs.reserveCapacity(current.elements.count)
        for el in current.elements {
            currentByID[el.id] = el
            currentIDs.append(el.id)
        }

        var targetIDs: [String] = []
        targetIDs.reserveCapacity(target.elements.count)
        var restoredElements: [String: ExcalidrawElement] = [:]

        for tEl in target.elements {
            targetIDs.append(tEl.id)
            if let cEl = currentByID[tEl.id] {
                if tEl.version == cEl.version
                    && tEl.versionNonce == cEl.versionNonce
                    && tEl.isDeleted == cEl.isDeleted
                    && tEl == cEl {
                    continue
                }
                restoredElements[tEl.id] = tEl
            } else {
                restoredElements[tEl.id] = tEl
            }
        }

        let restoredOrder: [String]? = (targetIDs == currentIDs) ? nil : targetIDs
        let restoredAppState: ExcalidrawAppState? = (target.appState == current.appState) ? nil : target.appState
        let targetFileIDs = Set(target.files.keys)
        let currentFileIDs = Set(current.files.keys)
        let restoredFileIDs: Set<String>? = (targetFileIDs == currentFileIDs) ? nil : targetFileIDs

        return HistoryPatch(
            restoredElements: restoredElements,
            restoredOrder: restoredOrder,
            restoredAppState: restoredAppState,
            restoredFileIDs: restoredFileIDs
        )
    }

    private func applyPatch(_ patch: HistoryPatch, to current: ExcalidrawDocument) -> ExcalidrawDocument {
        var next = current
        if let order = patch.restoredOrder {
            var currentByID: [String: ExcalidrawElement] = [:]
            currentByID.reserveCapacity(current.elements.count)
            for el in current.elements {
                currentByID[el.id] = el
            }
            var rebuilt: [ExcalidrawElement] = []
            rebuilt.reserveCapacity(order.count)
            for id in order {
                if let mod = patch.restoredElements[id] {
                    rebuilt.append(mod)
                } else if let existing = currentByID[id] {
                    rebuilt.append(existing)
                }
            }
            next.elements = rebuilt
        } else if !patch.restoredElements.isEmpty {
            for idx in next.elements.indices {
                let id = next.elements[idx].id
                if let mod = patch.restoredElements[id] {
                    next.elements[idx] = mod
                }
            }
        }

        if let appState = patch.restoredAppState {
            next.appState = appState
        }
        if let fileIDs = patch.restoredFileIDs {
            var rebuiltFiles: [String: ExcalidrawBinaryFile] = [:]
            rebuiltFiles.reserveCapacity(fileIDs.count)
            for id in fileIDs {
                if let f = assetPool[id] ?? current.files[id] {
                    rebuiltFiles[id] = f
                }
            }
            next.files = rebuiltFiles
        }
        return next
    }

    /// Begins a multi-frame interactive edit (e.g. dragging or resizing) so the entire
    /// gesture collapses into a single undo entry.
    public func beginInteractiveEdit() {
        guard !isInInteractiveEdit else { return }
        pushUndoSnapshot()
        isInInteractiveEdit = true
    }

    public func endInteractiveEdit() {
        isInInteractiveEdit = false
        compactPendingUndoSnapshotIfNeeded()
        updateHistoryFlags()
    }

    public func undo() {
        compactPendingUndoSnapshotIfNeeded()
        guard let undoPatch = undoPatches.popLast() else { return }
        let restored = applyPatch(undoPatch, to: document)
        let redoPatch = Self.makePatch(restoring: document, from: restored)
        redoPatches.append(redoPatch)
        document = restored
        pruneSelectionToActiveElements()
        isDirty = true
        updateHistoryFlags()
    }

    public func redo() {
        compactPendingUndoSnapshotIfNeeded()
        guard let redoPatch = redoPatches.popLast() else { return }
        let restored = applyPatch(redoPatch, to: document)
        let undoPatch = Self.makePatch(restoring: document, from: restored)
        undoPatches.append(undoPatch)
        if undoPatches.count > maxHistoryCount {
            undoPatches.removeFirst(undoPatches.count - maxHistoryCount)
        }
        document = restored
        pruneSelectionToActiveElements()
        isDirty = true
        updateHistoryFlags()
    }

    private func pushUndoSnapshot() {
        compactPendingUndoSnapshotIfNeeded()
        var stripped = document
        let fileKeys = Set(stripped.files.keys)
        stripped.files = [:]
        uncompactedSnapshot = stripped
        uncompactedFileIDs = fileKeys
        if (undoPatches.count + 1) > maxHistoryCount && !undoPatches.isEmpty {
            undoPatches.removeFirst((undoPatches.count + 1) - maxHistoryCount)
        }
        redoPatches.removeAll()
        updateHistoryFlags()
    }

    private func updateHistoryFlags() {
        canUndo = !undoPatches.isEmpty || uncompactedSnapshot != nil
        canRedo = !redoPatches.isEmpty
    }

    // MARK: Selection & Hit Testing

    public var selectedElements: [ExcalidrawElement] {
        guard !selectedElementIDs.isEmpty else { return [] }
        let index = spatialIndex
        return index.activeElements.filter { selectedElementIDs.contains($0.id) }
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
            spatialIndex.activeElements
                .filter { $0.containerId == nil }
                .map(\.id)
        )
    }

    public func clearSelection() {
        selectedElementIDs.removeAll()
    }

    public func selectElements(in sceneRect: CGRect) {
        selectedElementIDs = spatialIndex.topLevelElementIDs(intersecting: sceneRect)
    }

    /// Hit-tests top-most active element at `scenePoint` in `O(1)` average time via `spatialIndex`,
    /// resolving bound text labels to their parent container shape when applicable.
    public func hitTest(at scenePoint: CGPoint, tolerance: Double = 8.0) -> ExcalidrawElement? {
        let index = spatialIndex
        guard let hit = index.hitTestTopElement(at: scenePoint, tolerance: tolerance) else {
            return nil
        }
        if let containerId = hit.containerId,
           let container = index.elementsByID[containerId] {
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

        if var packed = document.elements[idx].packedPoints, !packed.isEmpty {
            let oldW = max(Double(oldBox.width), 1.0)
            let oldH = max(Double(oldBox.height), 1.0)
            let scaleX = max(Double(normalized.width), 1.0) / oldW
            let scaleY = max(Double(normalized.height), 1.0) / oldH
            let originX = Double(oldBox.minX)
            let originY = Double(oldBox.minY)
            let elX = document.elements[idx].x
            let elY = document.elements[idx].y
            for pIdx in packed.indices {
                let absX = elX + packed[pIdx].x
                let absY = elY + packed[pIdx].y
                packed[pIdx] = SIMD2<Double>((absX - originX) * scaleX, (absY - originY) * scaleY)
            }
            document.elements[idx].x = Double(normalized.minX)
            document.elements[idx].y = Double(normalized.minY)
            document.elements[idx].width = Double(normalized.width)
            document.elements[idx].height = Double(normalized.height)
            document.elements[idx].packedPoints = packed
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
        guard let payload = copySelectedElementsPayload() else { return [] }
        return pasteClipboardPayload(payload, at: nil, offset: offset)
    }

    // MARK: Clipboard (Copy / Cut / Paste — Web Excalidraw Compatible)

    /// Builds a portable `excalidraw/clipboard` payload containing all currently selected elements,
    /// their bound text labels, any arrows whose both endpoints are selected (plus arrow labels),
    /// and any referenced embedded binary files.
    public func copySelectedElementsPayload() -> ExcalidrawClipboardPayload? {
        let originals = selectedElements
        guard !originals.isEmpty else { return nil }

        var includedIDs = Set(originals.map(\.id))
        let active = document.activeElements

        // Include bound text labels inside selected shapes.
        for el in active {
            if let cid = el.containerId, includedIDs.contains(cid) {
                includedIDs.insert(el.id)
            }
        }

        // Include arrows/lines whose BOTH endpoints belong to the copied selection (and their labels).
        var includedArrows: Set<String> = []
        for el in active where el.type == .arrow || el.type == .line {
            if includedIDs.contains(el.id) { continue }
            if let sId = el.startBinding?.elementId,
               let eId = el.endBinding?.elementId,
               includedIDs.contains(sId) && includedIDs.contains(eId) {
                includedIDs.insert(el.id)
                includedArrows.insert(el.id)
            }
        }
        if !includedArrows.isEmpty {
            for el in active {
                if let cid = el.containerId, includedArrows.contains(cid) {
                    includedIDs.insert(el.id)
                }
            }
        }

        // Preserve original document z-order.
        let ordered = active.filter { includedIDs.contains($0.id) }
        guard !ordered.isEmpty else { return nil }

        var copiedFiles: [String: ExcalidrawBinaryFile] = [:]
        for el in ordered {
            if let fileId = el.fileId, let file = document.files[fileId] {
                copiedFiles[fileId] = file
            }
        }

        return ExcalidrawClipboardPayload(
            elements: ordered,
            files: copiedFiles.isEmpty ? nil : copiedFiles
        )
    }

    /// Encodes the current selection as UTF-8 `excalidraw/clipboard` JSON data.
    public func encodeSelectedElementsToClipboardJSON() -> Data? {
        guard let payload = copySelectedElementsPayload() else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(payload)
    }

    /// Copies the current selection to `excalidraw/clipboard` JSON and deletes it in one undo step.
    public func cutSelectedElementsToClipboardJSON() -> Data? {
        guard let data = encodeSelectedElementsToClipboardJSON() else { return nil }
        deleteElements(ids: selectedElementIDs, recordHistory: true)
        return data
    }

    /// Decodes clipboard JSON produced by Excalidraw Studio or web Excalidraw (`excalidraw/clipboard`,
    /// a full `.excalidraw` document, or a raw array of `ExcalidrawElement`s).
    public static func decodeClipboardPayload(from data: Data) -> ExcalidrawClipboardPayload? {
        let decoder = JSONDecoder()
        if let payload = try? decoder.decode(ExcalidrawClipboardPayload.self, from: data),
           payload.type == "excalidraw/clipboard",
           !payload.elements.isEmpty {
            return payload
        }
        if let doc = try? decoder.decode(ExcalidrawDocument.self, from: data),
           doc.type == "excalidraw",
           !doc.activeElements.isEmpty {
            return ExcalidrawClipboardPayload(
                elements: doc.activeElements,
                files: doc.files.isEmpty ? nil : doc.files
            )
        }
        if let elements = try? decoder.decode([ExcalidrawElement].self, from: data),
           !elements.isEmpty {
            return ExcalidrawClipboardPayload(elements: elements)
        }
        return nil
    }

    /// Pastes a decoded clipboard payload with freshly remapped element IDs and bindings.
    ///
    /// - Parameters:
    ///   - payload: Decoded Excalidraw clipboard payload.
    ///   - centerScenePoint: Optional target center in scene coordinates (e.g. cursor position or
    ///     viewport center). When `nil`, shifts elements by `offset`.
    ///   - offset: Fallback translation vector applied when `centerScenePoint` is `nil`.
    @discardableResult
    public func pasteClipboardPayload(
        _ payload: ExcalidrawClipboardPayload,
        at centerScenePoint: CGPoint? = nil,
        offset: CGVector = CGVector(dx: 24, dy: 24)
    ) -> [ExcalidrawElement] {
        let activeSource = payload.elements.filter { !$0.isDeleted }
        guard !activeSource.isEmpty else { return [] }

        pushUndoSnapshot()
        let nowMs = ExcalidrawElement.currentTimestampMs()

        let dx: Double
        let dy: Double
        if let targetCenter = centerScenePoint,
           let bounds = ElementGeometry.sceneBounds(of: activeSource) {
            dx = Double(targetCenter.x - bounds.midX)
            dy = Double(targetCenter.y - bounds.midY)
        } else {
            dx = Double(offset.dx)
            dy = Double(offset.dy)
        }

        var idMap: [String: String] = [:]
        idMap.reserveCapacity(activeSource.count)
        for el in activeSource {
            idMap[el.id] = UUID().uuidString
        }

        var clones: [ExcalidrawElement] = []
        clones.reserveCapacity(activeSource.count)
        for orig in activeSource {
            var copy = orig
            copy.id = idMap[orig.id] ?? UUID().uuidString
            copy.x += dx
            copy.y += dy
            copy.seed = ExcalidrawElement.randomSeed()
            copy.version = 1
            copy.versionNonce = (copy.seed &+ 17) & 0x7FFF_FFFF
            copy.updated = nowMs
            copy.isDeleted = false

            if let cid = copy.containerId {
                copy.containerId = idMap[cid]
            }
            if let bound = copy.boundElements {
                let remapped = bound.compactMap { item -> BoundElement? in
                    guard let mapped = idMap[item.id] else { return nil }
                    return BoundElement(id: mapped, type: item.type)
                }
                copy.boundElements = remapped.isEmpty ? nil : remapped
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

        if let copiedFiles = payload.files {
            for (fileId, file) in copiedFiles where document.files[fileId] == nil {
                document.files[fileId] = file
            }
        }

        document.elements.append(contentsOf: clones)
        selectedElementIDs = Set(clones.filter { $0.containerId == nil }.map(\.id))
        isDirty = true
        return clones
    }

    /// Pastes plain text onto the canvas as a new standalone text element centered at `centerScenePoint`.
    @discardableResult
    public func pastePlainText(
        _ rawText: String,
        at centerScenePoint: CGPoint,
        measuredSize: CGSize? = nil
    ) -> ExcalidrawElement? {
        let normalized = rawText.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        let size = measuredSize ?? ExcalidrawElement.estimateTextSize(
            text: normalized,
            fontSize: activeFontSize
        )
        let textEl = ExcalidrawElement.makeText(
            text: normalized,
            x: Double(centerScenePoint.x) - Double(size.width) * 0.5,
            y: Double(centerScenePoint.y) - Double(size.height) * 0.5,
            width: Double(size.width),
            height: Double(size.height),
            strokeColor: activeStrokeColor,
            fontSize: activeFontSize,
            fontFamily: 5,
            textAlign: TextAlign.left.rawValue,
            opacity: activeOpacity
        )
        addElement(textEl, select: true, recordHistory: true)
        return textEl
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
