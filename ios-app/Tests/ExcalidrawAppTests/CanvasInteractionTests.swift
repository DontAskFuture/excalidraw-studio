import CoreGraphics
import ExcalidrawCore
import ExcalidrawSync
import Foundation
import Testing
@testable import ExcalidrawApp

@Suite("ExcalidrawApp Canvas Interactions")
struct CanvasInteractionTests {

    @MainActor
    @Test("Selecting an element and pressing delete removes it and supports undo")
    func selectElementAndDeleteViaKeyboardHelper() throws {
        let store = SceneStore()
        let rect = ExcalidrawElement.makeRectangle(id: "rect-del", x: 100, y: 100, width: 120, height: 80, backgroundColor: "#e7f5ff")
        store.addElement(rect, select: false)

        let controller = CanvasInteractionController(sceneStore: store, renderer: nil)
        // Click inside the rectangle to select it.
        controller.handlePointerDown(viewPoint: CGPoint(x: 160, y: 140))
        controller.handlePointerUp(viewPoint: CGPoint(x: 160, y: 140))
        #expect(store.selectedElementIDs == ["rect-del"])

        // Pressing Delete removes the element cleanly.
        #expect(controller.handleDeleteKey() == true)
        #expect(store.document.activeElements.isEmpty)
        #expect(store.selectedElementIDs.isEmpty)

        // Pressing Delete with empty selection returns false.
        #expect(controller.handleDeleteKey() == false)

        // Undo restores the deleted element.
        store.undo()
        #expect(store.document.activeElements.count == 1)
    }

    @MainActor
    @Test("Multi-point line creation by clicking places 3+ points and commits a curved line")
    func multiPointLineCreationAndFinish() throws {
        let store = SceneStore()
        store.activeTool = .line
        store.activeLinearCurved = true
        let controller = CanvasInteractionController(sceneStore: store, renderer: nil)

        // Click 1: quick click starts multi-point linear creation.
        controller.handlePointerDown(viewPoint: CGPoint(x: 40, y: 120))
        controller.handlePointerUp(viewPoint: CGPoint(x: 40, y: 120))
        #expect(controller.isCreatingMultiPointLinear)

        // Move & Click 2: adds second vertex.
        controller.handleHover(viewPoint: CGPoint(x: 140, y: 60))
        controller.handlePointerDown(viewPoint: CGPoint(x: 140, y: 60))
        controller.handlePointerUp(viewPoint: CGPoint(x: 140, y: 60))
        #expect(controller.isCreatingMultiPointLinear)

        // Move & Click 3: adds third vertex, then double-click / finish commits.
        controller.handleHover(viewPoint: CGPoint(x: 240, y: 120))
        controller.handlePointerDown(viewPoint: CGPoint(x: 240, y: 120))
        controller.handlePointerUp(viewPoint: CGPoint(x: 240, y: 120))
        controller.finishMultiPointLinear(commitTrailingPoint: nil)

        #expect(!controller.isCreatingMultiPointLinear)
        #expect(store.activeTool == .select)
        #expect(store.document.activeElements.count == 1)

        let line = try #require(store.document.activeElements.first)
        #expect(line.type == .line)
        #expect(line.packedPoints?.count == 3)
        #expect(ElementGeometry.isCurvedLinear(line))
        #expect(store.selectedElementIDs == [line.id])
    }

    @MainActor
    @Test("Dragging a straight line midpoint bends it into a 3-point curve and deleting interior vertex works")
    func dragStraightLineMidpointToCurveAndDeleteVertex() throws {
        let store = SceneStore()
        let line = ExcalidrawElement.makeLine(
            id: "straight-1",
            x: 50,
            y: 150,
            points: [[0, 0], [200, 0]],
            roundness: nil
        )
        store.addElement(line, select: true)
        store.activeTool = .select

        let controller = CanvasInteractionController(sceneStore: store, renderer: nil)

        // Grab midpoint handle at (150, 150) and drag up to (150, 80).
        controller.handlePointerDown(viewPoint: CGPoint(x: 150, y: 150))
        controller.handlePointerMoved(viewPoint: CGPoint(x: 150, y: 80))
        controller.handlePointerUp(viewPoint: CGPoint(x: 150, y: 80))

        let curved = try #require(store.document.element(withID: "straight-1"))
        #expect(curved.packedPoints?.count == 3)
        #expect(ElementGeometry.isCurvedLinear(curved))
        let pts = ElementGeometry.linearScenePoints(of: curved)
        #expect(abs(pts[1].y - 80.0) < 1.0)

        // First Delete removes the focused interior bend vertex (returning to 2 points).
        #expect(controller.handleDeleteKey() == true)
        #expect(store.document.element(withID: "straight-1")?.packedPoints?.count == 2)

        // Second Delete deletes the line element itself.
        #expect(controller.handleDeleteKey() == true)
        #expect(store.document.activeElements.isEmpty)
    }

    @MainActor
    @Test("Default board is dots on white and dark mode plus default background persist cleanly")
    func defaultBoardIsDotsOnWhiteAndDarkModePersists() async throws {
        let suiteName = "dev.excalidraw.studio.tests.theme.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("excalidraw-theme-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let localStore = LocalFileWorkspaceStore(rootURL: tempDir)

        let vm = WorkspaceViewModel(userDefaults: defaults, initialClient: localStore)
        // Fresh default: Dots grid on White (#ffffff) board, System appearance.
        #expect(vm.gridMode.rawValue == 1) // CanvasGridMode.dots
        #expect(vm.defaultCanvasBackgroundHex == "#ffffff")
        #expect(vm.appearanceMode == .system)

        // Toggle Dark Mode and change default background + grid style.
        vm.toggleDarkMode()
        #expect(vm.appearanceMode == .dark)
        #expect(vm.effectiveDarkMode == true)
        vm.defaultCanvasBackgroundHex = "#fff9db"
        vm.setCanvasBackground("#e7f5ff")
        #expect(vm.sceneStore.document.appState.viewBackgroundColor == "#e7f5ff")

        // Creating a new scene inherits defaultCanvasBackgroundHex.
        let project = try await localStore.createProject(name: "Theme Test")
        await vm.createScene(inProject: project.slug, name: "Warm Scene")
        #expect(vm.sceneStore.document.appState.viewBackgroundColor == "#fff9db")

        // New ViewModel reading the same UserDefaults restores Dark Mode & default background.
        let restored = WorkspaceViewModel(userDefaults: defaults, initialClient: localStore)
        #expect(restored.appearanceMode == .dark)
        #expect(restored.effectiveDarkMode == true)
        #expect(restored.defaultCanvasBackgroundHex == "#fff9db")
    }

    #if os(macOS)
    @MainActor
    @Test("macOS hover tracks paste cursor silently without drawing the Metal hover ring")
    func macOSHoverDisablesMetalCursorRing() {
        let store = SceneStore()
        let controller = CanvasInteractionController(sceneStore: store, renderer: nil)
        #expect(controller.showsMetalHoverCursor == false)

        controller.handleHover(viewPoint: CGPoint(x: 160, y: 220))
        #expect(controller.lastHoverScenePoint != nil)
        #expect(controller.hasActiveMetalHoverCursor == false)

        controller.handleHover(viewPoint: nil)
        #expect(controller.lastHoverScenePoint == nil)
        #expect(controller.hasActiveMetalHoverCursor == false)
    }
    #endif
}
