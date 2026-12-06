import Foundation
import CoreGraphics
import Testing
@testable import ExcalidrawCore

@Suite("ExcalidrawCore")
struct ExcalidrawCoreTests {

    // MARK: - 1. Lossless JSON & Rust Server Schema Compatibility

    @Test("Lossless round-trip of rust-server bootstrap_architecture_scene fixture")
    func bootstrapArchitectureSceneLosslessRoundTrip() throws {
        // Exact fixture matching `bootstrap_architecture_scene` in `rust-server/src/storage.rs`
        let fixture = """
        {
          "type": "excalidraw",
          "version": 2,
          "source": "http://localhost:3001",
          "elements": [
            {
              "id": "box-browser",
              "type": "rectangle",
              "x": 40.0,
              "y": 100.0,
              "width": 230.0,
              "height": 130.0,
              "angle": 0,
              "strokeColor": "#1971c2",
              "backgroundColor": "#e7f5ff",
              "fillStyle": "solid",
              "strokeWidth": 2,
              "strokeStyle": "solid",
              "roughness": 1,
              "opacity": 100,
              "groupIds": [],
              "frameId": null,
              "index": "a0",
              "roundness": { "type": 3 },
              "seed": 101,
              "version": 1,
              "versionNonce": 111,
              "isDeleted": false,
              "boundElements": [{ "id": "txt-browser", "type": "text" }],
              "updated": 1730000000000,
              "link": null,
              "locked": false
            },
            {
              "id": "txt-browser",
              "type": "text",
              "x": 55.0,
              "y": 125.0,
              "width": 200.0,
              "height": 80.0,
              "angle": 0,
              "strokeColor": "#1971c2",
              "backgroundColor": "transparent",
              "fillStyle": "solid",
              "strokeWidth": 2,
              "strokeStyle": "solid",
              "roughness": 1,
              "opacity": 100,
              "groupIds": [],
              "frameId": null,
              "index": "a1",
              "roundness": null,
              "seed": 102,
              "version": 1,
              "versionNonce": 112,
              "isDeleted": false,
              "boundElements": null,
              "updated": 1730000000000,
              "link": null,
              "locked": false,
              "text": "1. Browser Excalidraw UI\\nSidebar + onChange\\nexportScene(PNG/SVG)",
              "fontSize": 16,
              "fontFamily": 5,
              "textAlign": "center",
              "verticalAlign": "middle",
              "containerId": "box-browser",
              "originalText": "1. Browser Excalidraw UI\\nSidebar + onChange\\nexportScene(PNG/SVG)",
              "autoResize": true,
              "lineHeight": 1.25
            },
            {
              "id": "arr-1",
              "type": "arrow",
              "x": 275.0,
              "y": 165.0,
              "width": 70.0,
              "height": 0.0,
              "angle": 0,
              "strokeColor": "#495057",
              "backgroundColor": "transparent",
              "fillStyle": "solid",
              "strokeWidth": 2,
              "strokeStyle": "solid",
              "roughness": 1,
              "opacity": 100,
              "groupIds": [],
              "frameId": null,
              "index": "a2",
              "roundness": { "type": 2 },
              "seed": 103,
              "version": 1,
              "versionNonce": 113,
              "isDeleted": false,
              "boundElements": [],
              "updated": 1730000000000,
              "link": null,
              "locked": false,
              "points": [[0.0, 0.0], [70.0, 0.0]],
              "lastCommittedPoint": null,
              "startBinding": null,
              "endBinding": null,
              "startArrowhead": null,
              "endArrowhead": "arrow",
              "elbowed": false
            }
          ],
          "appState": {
            "viewBackgroundColor": "#ffffff",
            "gridSize": 20,
            "zoom": { "value": 1.25 }
          },
          "files": {}
        }
        """

        let data = Data(fixture.utf8)
        let decoded = try JSONDecoder().decode(ExcalidrawDocument.self, from: data)
        #expect(decoded.type == "excalidraw")
        #expect(decoded.version == 2)
        #expect(decoded.source == "http://localhost:3001")
        #expect(decoded.elements.count == 3)
        #expect(decoded.elements[0].id == "box-browser")
        #expect(decoded.elements[0].index == "a0")
        #expect(decoded.elements[0].roundness == Roundness(type: 3))
        #expect(decoded.elements[0].boundElements == [BoundElement(id: "txt-browser", type: "text")])
        #expect(decoded.elements[1].containerId == "box-browser")
        #expect(decoded.elements[2].endArrowhead == "arrow")
        #expect(decoded.elements[2].points == [[0.0, 0.0], [70.0, 0.0]])
        #expect(decoded.appState.viewBackgroundColor == "#ffffff")
        #expect(decoded.appState.gridSize == 20)
        #expect(decoded.appState.zoom?.value == 1.25)

        let reencoded = try JSONEncoder().encode(decoded)
        let roundTripped = try JSONDecoder().decode(ExcalidrawDocument.self, from: reencoded)
        #expect(roundTripped == decoded)
    }

    @Test("Preserves unknown JSON keys across document, elements, appState, and binary files")
    func unknownKeysPreservedLosslessly() throws {
        let json = """
        {
          "type": "excalidraw",
          "version": 2,
          "source": "https://excalidraw.com",
          "customTopLevel": { "author": "mcp", "tags": ["arch", "v2"] },
          "elements": [
            {
              "id": "el-custom",
              "type": "rectangle",
              "x": 10,
              "y": 20,
              "width": 100,
              "height": 50,
              "angle": 0,
              "strokeColor": "#1e1e1e",
              "backgroundColor": "transparent",
              "fillStyle": "hachure",
              "strokeWidth": 2,
              "strokeStyle": "solid",
              "roughness": 1,
              "opacity": 100,
              "groupIds": [],
              "frameId": null,
              "roundness": null,
              "seed": 42,
              "version": 3,
              "versionNonce": 99,
              "isDeleted": false,
              "boundElements": [],
              "updated": 1700000000,
              "link": null,
              "locked": false,
              "customData": { "nodeRole": "gateway", "latencyMs": 12.5, "critical": true },
              "futureFlag": null
            },
            {
              "id": "el-future-type",
              "type": "embeddable",
              "x": 0,
              "y": 0,
              "width": 200,
              "height": 100,
              "seed": 99
            }
          ],
          "appState": {
            "viewBackgroundColor": "#f8f9fa",
            "exportWithDarkMode": true,
            "collaborators": [],
            "customStudioMeta": { "zoomPreset": 2 }
          },
          "files": {
            "img-1": {
              "id": "img-1",
              "mimeType": "image/png",
              "dataURL": "data:image/png;base64,AAAA",
              "created": 1700000000,
              "extraChecksum": "sha256:abc"
            }
          }
        }
        """

        let doc = try JSONDecoder().decode(ExcalidrawDocument.self, from: Data(json.utf8))
        #expect(doc.extraFields["customTopLevel"]?.objectValue?["author"]?.stringValue == "mcp")
        #expect(doc.elements[0].extraFields["customData"]?.objectValue?["nodeRole"]?.stringValue == "gateway")
        #expect(doc.elements[0].extraFields["customData"]?.objectValue?["critical"]?.boolValue == true)
        #expect(doc.elements[0].extraFields["futureFlag"] == .null)
        #expect(doc.elements[1].rawTypeOverride == "embeddable")
        #expect(doc.appState.extraFields["exportWithDarkMode"] == .bool(true))
        #expect(doc.appState.extraFields["customStudioMeta"]?.objectValue?["zoomPreset"]?.intValue == 2)
        #expect(doc.files["img-1"]?.extraFields["extraChecksum"]?.stringValue == "sha256:abc")

        let encoded = try JSONEncoder().encode(doc)
        let decodedAgain = try JSONDecoder().decode(ExcalidrawDocument.self, from: encoded)
        #expect(decodedAgain == doc)
        #expect(decodedAgain.elements[1].rawTypeOverride == "embeddable")
    }

    @Test("ElementBinding preserves Excalidraw v2 mode and unknown binding keys losslessly")
    func elementBindingLosslessRoundTrip() throws {
        let arrowJSON = """
        {
          "id": "Browser_Excalidraw_UI_Rust_Axum_Server",
          "type": "arrow",
          "x": 279.48,
          "y": 179.01,
          "width": 60,
          "height": 0.002,
          "angle": 0,
          "strokeColor": "#1e1e1e",
          "backgroundColor": "transparent",
          "fillStyle": "solid",
          "strokeWidth": 2,
          "strokeStyle": "solid",
          "roughness": 1,
          "opacity": 100,
          "groupIds": [],
          "frameId": null,
          "roundness": { "type": 2 },
          "seed": 1628130842,
          "version": 7,
          "versionNonce": 270123802,
          "isDeleted": false,
          "boundElements": [],
          "updated": 1794869660108,
          "link": null,
          "locked": false,
          "points": [[0, 0], [60, 0.002]],
          "startBinding": {
            "elementId": "Browser_Excalidraw_UI",
            "fixedPoint": [1, 0.5001],
            "mode": "orbit",
            "customHint": { "anchor": "east" }
          },
          "endBinding": {
            "elementId": "Rust_Axum_Server",
            "fixedPoint": [0, 0.5001],
            "mode": "orbit"
          },
          "startArrowhead": null,
          "endArrowhead": "arrow",
          "elbowed": false
        }
        """

        let decoded = try JSONDecoder().decode(ExcalidrawElement.self, from: Data(arrowJSON.utf8))
        #expect(decoded.startBinding?.elementId == "Browser_Excalidraw_UI")
        #expect(decoded.startBinding?.mode == "orbit")
        #expect(decoded.startBinding?.fixedPoint == [1, 0.5001])
        #expect(decoded.startBinding?.extraFields["customHint"]?.objectValue?["anchor"]?.stringValue == "east")
        #expect(decoded.endBinding?.mode == "orbit")

        let reencoded = try JSONEncoder().encode(decoded)
        let rawObj = try #require(JSONSerialization.jsonObject(with: reencoded) as? [String: Any])
        let startObj = try #require(rawObj["startBinding"] as? [String: Any])
        let endObj = try #require(rawObj["endBinding"] as? [String: Any])
        #expect(startObj["mode"] as? String == "orbit")
        #expect((startObj["customHint"] as? [String: Any])?["anchor"] as? String == "east")
        #expect(endObj["mode"] as? String == "orbit")

        let roundTripped = try JSONDecoder().decode(ExcalidrawElement.self, from: reencoded)
        #expect(roundTripped == decoded)
    }

    @Test("Decodes and encodes Rust server API models with snake_case keys")
    func rustServerModelsCodable() throws {
        let projectJSON = """
        {
          "slug": "default",
          "name": "Default Workspace",
          "created_at": 1730000000,
          "updated_at": 1730000050,
          "scenes": [
            { "slug": "architecture", "name": "System Architecture", "updated_at": 1730000050 }
          ]
        }
        """
        let project = try JSONDecoder().decode(ProjectSummary.self, from: Data(projectJSON.utf8))
        #expect(project.slug == "default")
        #expect(project.scenes.count == 1)
        #expect(project.scenes[0].updatedAt == 1730000050)

        let codeJSON = """
        {
          "mermaid": "flowchart LR\\n  A --> B",
          "plantuml": null,
          "mmd_path": "/tmp/architecture.mmd",
          "puml_path": "/tmp/architecture.puml",
          "external_change": "mermaid"
        }
        """
        let codeDoc = try JSONDecoder().decode(SceneCodeDocument.self, from: Data(codeJSON.utf8))
        #expect(codeDoc.mermaid == "flowchart LR\n  A --> B")
        #expect(codeDoc.plantuml == nil)
        #expect(codeDoc.externalChange == "mermaid")

        let eventJSON = """
        {
          "event_id": "1234-1730000050-7",
          "kind": "scene_updated",
          "project": "default",
          "scene": "architecture",
          "source": "mcp",
          "client_id": "ios-client-1",
          "updated_at": 1730000050
        }
        """
        let event = try JSONDecoder().decode(StudioLiveEvent.self, from: Data(eventJSON.utf8))
        #expect(event.eventId == "1234-1730000050-7")
        #expect(event.clientId == "ios-client-1")

        let storageJSON = """
        {
          "data_dir": "/Users/test/Excalidraw",
          "default_data_dir": "/Users/test/Default",
          "is_custom_data_dir": true
        }
        """
        let status = try JSONDecoder().decode(StorageConfigStatus.self, from: Data(storageJSON.utf8))
        #expect(status.isCustomDataDir == true)
        #expect(status.dataDir == "/Users/test/Excalidraw")
    }

    @Test("Parses hex and transparent colors accurately")
    func rgbaColorHexParsing() throws {
        let solid = try #require(RGBAColor(hex: "#1971c2"))
        #expect(abs(solid.r - Double(0x19) / 255.0) < 1e-4)
        #expect(abs(solid.g - Double(0x71) / 255.0) < 1e-4)
        #expect(abs(solid.b - Double(0xc2) / 255.0) < 1e-4)
        #expect(abs(solid.a - 1.0) < 1e-4)

        let halfOpacity = try #require(RGBAColor(hex: "#ff0000", opacity: 50))
        #expect(abs(halfOpacity.a - 0.5) < 1e-4)

        let transparent = try #require(RGBAColor(hex: "transparent"))
        #expect(transparent.a == 0)
    }

    // MARK: - 2. Deterministic RoughGenerator

    @Test("RoughGenerator is strictly deterministic for identical seeds and varies for distinct seeds")
    func roughGeneratorDeterministicOutput() {
        let rect = ExcalidrawElement.makeRectangle(
            id: "r1",
            x: 20, y: 30, width: 160, height: 90,
            strokeColor: "#1971c2",
            backgroundColor: "#e7f5ff",
            fillStyle: FillStyle.hachure.rawValue,
            roughness: 1.5,
            roundness: .adaptive,
            seed: 777
        )
        let first = RoughGenerator.generate(for: rect)
        let second = RoughGenerator.generate(for: rect)
        #expect(first == second)
        #expect(!first.isEmpty)

        var diffSeed = rect
        diffSeed.seed = 778
        let third = RoughGenerator.generate(for: diffSeed)
        #expect(first != third)
    }

    @Test("RoughGenerator produces primitives for all drawable shapes, fills, and arrowheads")
    func roughGeneratorCoversAllShapesAndFills() {
        let shapes: [ExcalidrawElement] = [
            ExcalidrawElement.makeRectangle(x: 0, y: 0, width: 100, height: 60, backgroundColor: "#e7f5ff", fillStyle: "solid", roundness: nil, seed: 1),
            ExcalidrawElement.makeRectangle(x: 0, y: 0, width: 100, height: 60, backgroundColor: "#e7f5ff", fillStyle: "cross-hatch", roundness: .adaptive, seed: 2),
            ExcalidrawElement.makeEllipse(x: 10, y: 10, width: 120, height: 80, backgroundColor: "#ebfbee", fillStyle: "zigzag", seed: 3),
            ExcalidrawElement.makeDiamond(x: 0, y: 0, width: 120, height: 100, backgroundColor: "#fff4e6", fillStyle: "hachure", seed: 4),
            ExcalidrawElement.makeArrow(x: 0, y: 0, points: [[0, 0], [80, 40], [160, 20]], startArrowhead: "dot", endArrowhead: "triangle", seed: 5),
            ExcalidrawElement.makeLine(x: 0, y: 0, points: [[0, 0], [50, 50]], roughness: 0, seed: 6),
            ExcalidrawElement.makeFrame(name: "Zone", x: 0, y: 0, width: 300, height: 200, seed: 7)
        ]

        for el in shapes {
            let prims = RoughGenerator.generate(for: el)
            #expect(!prims.isEmpty)
            #expect(prims == RoughGenerator.generate(for: el))
        }

        // Deleted element emits nothing
        var deleted = shapes[0]
        deleted.isDeleted = true
        #expect(RoughGenerator.generate(for: deleted).isEmpty)
    }

    @Test("RoughGenerator emits pressure-modulated variableWidthStroke for freedraw")
    func roughGeneratorFreedrawVariableWidth() throws {
        let pts = [
            FreehandPoint(x: 0, y: 0, pressure: 0.2),
            FreehandPoint(x: 20, y: 5, pressure: 0.8),
            FreehandPoint(x: 40, y: 10, pressure: 0.9),
            FreehandPoint(x: 60, y: 12, pressure: 0.3)
        ]
        let el = try #require(
            FreehandConverter.toElement(
                points: pts,
                strokeWidth: 3.0,
                epsilon: 0,
                smoothPasses: 0,
                simulatePressure: false
            )
        )
        let prims = RoughGenerator.generate(for: el)
        #expect(prims.count == 1)
        if case .variableWidthStroke(let samples, _, _) = prims[0] {
            #expect(samples.count == 4)
            #expect(samples[1].width > samples[0].width)
            #expect(samples[2].width > samples[3].width)
        } else {
            Issue.record("Expected variableWidthStroke primitive")
        }
    }

    // MARK: - 3. Arrow Border Anchoring & Hit-Testing

    @Test("Arrow border anchoring matches rust-server diagram.rs anchor_point")
    func arrowBorderAnchoringMatchesRustServer() {
        // Rectangle centered at (100, 100), w=100, h=60 -> right border at x=150, +6px gap => x=156
        let rect = ExcalidrawElement.makeRectangle(x: 50, y: 70, width: 100, height: 60)
        let rightAnchor = ElementGeometry.anchorPoint(for: rect, toward: CGPoint(x: 300, y: 100), gap: 6.0)
        #expect(abs(Double(rightAnchor.x) - 156.0) < 1e-4)
        #expect(abs(Double(rightAnchor.y) - 100.0) < 1e-4)

        // Ellipse centered at (100, 100), rx=50, ry=40 -> top anchor at (100, 60 - 6 = 54)
        let ellipse = ExcalidrawElement.makeEllipse(x: 50, y: 60, width: 100, height: 80)
        let topAnchor = ElementGeometry.anchorPoint(for: ellipse, toward: CGPoint(x: 100, y: 0), gap: 6.0)
        #expect(abs(Double(topAnchor.x) - 100.0) < 1e-4)
        #expect(abs(Double(topAnchor.y) - 54.0) < 1e-4)

        // Diamond centered at (100, 100), rx=60, ry=40 -> diagonal 45 deg anchor
        let diamond = ExcalidrawElement.makeDiamond(x: 40, y: 60, width: 120, height: 80)
        let diagAnchor = ElementGeometry.anchorPoint(for: diamond, toward: CGPoint(x: 200, y: 200), gap: 6.0)
        let expected = 100.0 + 24.0 + 6.0 / sqrt(2.0)
        #expect(abs(Double(diagAnchor.x) - expected) < 1e-4)
        #expect(abs(Double(diagAnchor.y) - expected) < 1e-4)
    }

    @Test("Hit-testing accurately handles filled/hollow shapes, diamonds, arrows, and rotation")
    func hitTestingShapesLinesAndRotation() {
        let filledRect = ExcalidrawElement.makeRectangle(x: 100, y: 100, width: 120, height: 80, backgroundColor: "#e7f5ff")
        #expect(ElementGeometry.hitTest(point: CGPoint(x: 160, y: 140), element: filledRect))
        #expect(!ElementGeometry.hitTest(point: CGPoint(x: 50, y: 50), element: filledRect))

        // Hollow rectangle hits border but misses deep interior
        let hollowRect = ExcalidrawElement.makeRectangle(x: 100, y: 100, width: 120, height: 80, backgroundColor: "transparent")
        #expect(ElementGeometry.hitTest(point: CGPoint(x: 100, y: 140), element: hollowRect))
        #expect(!ElementGeometry.hitTest(point: CGPoint(x: 160, y: 140), element: hollowRect))

        // Filled diamond excludes outer bounding-box corners
        let diamond = ExcalidrawElement.makeDiamond(x: 0, y: 0, width: 100, height: 100, backgroundColor: "#fff4e6")
        #expect(ElementGeometry.hitTest(point: CGPoint(x: 50, y: 50), element: diamond))
        #expect(!ElementGeometry.hitTest(point: CGPoint(x: 2, y: 2), element: diamond, tolerance: 2.0))

        // Arrow hit along segment, miss far away
        let arrow = ExcalidrawElement.makeArrow(x: 0, y: 0, points: [[0, 0], [100, 0]])
        #expect(ElementGeometry.hitTest(point: CGPoint(x: 50, y: 3), element: arrow))
        #expect(!ElementGeometry.hitTest(point: CGPoint(x: 50, y: 30), element: arrow))

        // Rotated rectangle (90 degrees): 100x20 rect centered at (50, 50) becomes 20x100
        var rotated = ExcalidrawElement.makeRectangle(x: 0, y: 40, width: 100, height: 20, backgroundColor: "#e7f5ff")
        rotated.angle = Double.pi / 2.0
        #expect(ElementGeometry.hitTest(point: CGPoint(x: 50, y: 5), element: rotated))
        #expect(!ElementGeometry.hitTest(point: CGPoint(x: 5, y: 50), element: rotated, tolerance: 2.0))

        // Resize handles cover all 8 anchor points
        let handles = ElementGeometry.resizeHandles(for: CGRect(x: 10, y: 20, width: 100, height: 60))
        #expect(handles.count == 8)
        #expect(handles[.topLeft] == CGPoint(x: 10, y: 20))
        #expect(handles[.bottomRight] == CGPoint(x: 110, y: 80))
    }

    // MARK: - 4. FreehandConverter Smoothing & Simplification

    @Test("FreehandConverter simplifies, smooths, normalizes, and round-trips strokes")
    func freehandConverterSmoothingSimplificationAndRoundTrip() throws {
        var raw: [FreehandPoint] = []
        for i in 0...50 {
            let x = Double(i) * 4.0
            let jitter = (i % 2 == 0) ? 0.3 : -0.3
            raw.append(FreehandPoint(x: x, y: 100.0 + jitter, pressure: 0.6, timestamp: Double(i) / 120.0))
        }
        for j in 1...25 {
            let y = 100.0 + Double(j) * 4.0
            raw.append(FreehandPoint(x: 200.0, y: y, pressure: 0.9, timestamp: Double(50 + j) / 120.0))
        }

        let simplified = FreehandConverter.simplify(raw, epsilon: 1.5)
        #expect(simplified.count < 10)
        #expect(simplified.first?.x == 0.0)
        #expect(simplified.last?.y == 200.0)

        let el = try #require(
            FreehandConverter.toElement(points: raw, strokeColor: "#e03131", strokeWidth: 3.0)
        )
        #expect(el.type == .freedraw)
        #expect(el.points?.count == el.pressures?.count)
        #expect(abs(el.x - 0.0) < 1.0)
        #expect(abs(el.width - 200.0) < 1.5)
        #expect(abs(el.height - 100.0) < 1.5)

        let back = FreehandConverter.toPoints(from: el)
        #expect(back.count == el.points?.count)
        #expect(abs(try #require(back.first).x - 0.0) < 1.0)
        #expect(abs(try #require(back.last).x - 200.0) < 1.0)
        #expect(abs(try #require(back.last).y - 200.0) < 1.0)

        #expect(FreehandConverter.toElement(points: []) == nil)
    }

    // MARK: - 5. CanvasCamera Transforms

    @Test("CanvasCamera transforms, cursor-anchored zoom, and fit-to-bounds")
    func canvasCameraTransformsZoomAndFit() {
        var cam = CanvasCamera(scrollX: 40, scrollY: -25, zoom: 1.5)
        let scenePt = CGPoint(x: 123.5, y: -45.25)
        let screenPt = cam.sceneToScreen(scenePt)
        let roundTrip = cam.screenToScene(screenPt)
        #expect(abs(Double(roundTrip.x) - Double(scenePt.x)) < 1e-6)
        #expect(abs(Double(roundTrip.y) - Double(scenePt.y)) < 1e-6)

        // Zoom at a screen point keeps the underlying scene point fixed
        let cursor = CGPoint(x: 320, y: 240)
        let before = cam.screenToScene(cursor)
        cam.zoomAt(screenPoint: cursor, factor: 2.0)
        let after = cam.screenToScene(cursor)
        #expect(abs(Double(after.x) - Double(before.x)) < 1e-6)
        #expect(abs(Double(after.y) - Double(before.y)) < 1e-6)
        #expect(abs(cam.zoom - 3.0) < 1e-6)

        // Fit centers bounds inside viewport
        let bounds = CGRect(x: 100, y: 200, width: 400, height: 200)
        let viewport = CGSize(width: 1000, height: 600)
        cam.fit(bounds: bounds, viewportSize: viewport, padding: 50)
        let centerScreen = cam.sceneToScreen(CGPoint(x: bounds.midX, y: bounds.midY))
        #expect(abs(Double(centerScreen.x) - 500.0) < 1e-4)
        #expect(abs(Double(centerScreen.y) - 300.0) < 1e-4)
    }

    // MARK: - 6. SceneStore Undo/Redo, Bound Moves & Remote Sync

    @MainActor
    @Test("SceneStore enforces 100-step undo/redo cap and batches interactive edits")
    func sceneStoreUndoRedoAndHistoryCap() {
        let store = SceneStore(maxHistoryCount: 100)
        #expect(!store.canUndo)
        #expect(!store.canRedo)

        for i in 0..<110 {
            let rect = ExcalidrawElement.makeRectangle(id: "r-\(i)", x: Double(i * 10), y: 0, width: 50, height: 50)
            store.addElement(rect)
        }
        #expect(store.document.elements.count == 110)
        #expect(store.canUndo)
        #expect(store.isDirty)

        // History capped at 100 entries
        var undoCount = 0
        while store.canUndo {
            store.undo()
            undoCount += 1
        }
        #expect(undoCount == 100)
        #expect(store.document.elements.count == 10)
        #expect(store.canRedo)

        store.redo()
        #expect(store.document.elements.count == 11)

        // Interactive edit collapses multiple frame moves into 1 undo step
        store.beginInteractiveEdit()
        store.moveElements(ids: ["r-0"], dx: 5, dy: 0)
        store.moveElements(ids: ["r-0"], dx: 5, dy: 10)
        store.endInteractiveEdit()
        #expect(store.document.element(withID: "r-0")?.x == 10)
        #expect(store.document.element(withID: "r-0")?.y == 10)
        store.undo()
        #expect(store.document.element(withID: "r-0")?.x == 0)
        #expect(store.document.element(withID: "r-0")?.y == 0)
    }

    @MainActor
    @Test("SceneStore updates bound text and bound arrows on move, resize, duplicate, and delete")
    func sceneStoreBoundTextAndArrowUpdatesOnMoveAndDelete() throws {
        let store = SceneStore()

        var shapeA = ExcalidrawElement.makeRectangle(id: "A", x: 0, y: 0, width: 100, height: 60, backgroundColor: "#e7f5ff")
        shapeA.boundElements = [BoundElement(id: "txt-A", type: "text"), BoundElement(id: "arr-AB", type: "arrow")]
        let txtA = ExcalidrawElement.makeText(id: "txt-A", text: "Service A", x: 10, y: 20, width: 80, height: 20, containerId: "A")

        var shapeB = ExcalidrawElement.makeRectangle(id: "B", x: 300, y: 0, width: 100, height: 60, backgroundColor: "#ebfbee")
        shapeB.boundElements = [BoundElement(id: "arr-AB", type: "arrow")]

        let startAnchor = ElementGeometry.anchorPoint(for: shapeA, toward: CGPoint(x: 350, y: 30))
        let endAnchor = ElementGeometry.anchorPoint(for: shapeB, toward: CGPoint(x: 50, y: 30))
        var arrow = ExcalidrawElement.makeArrow(
            id: "arr-AB",
            x: Double(startAnchor.x),
            y: Double(startAnchor.y),
            points: [[0, 0], [Double(endAnchor.x - startAnchor.x), Double(endAnchor.y - startAnchor.y)]],
            startBinding: ElementBinding(elementId: "A", focus: 0, gap: 6),
            endBinding: ElementBinding(elementId: "B", focus: 0, gap: 6)
        )
        arrow.boundElements = [BoundElement(id: "arr-lbl", type: "text")]
        let arrowLabel = ExcalidrawElement.makeText(id: "arr-lbl", text: "HTTP", x: 180, y: 20, width: 40, height: 20, containerId: "arr-AB")

        store.addElements([shapeA, txtA, shapeB, arrow, arrowLabel])

        // Hit-testing bound text resolves to container shape A
        let hit = store.hitTest(at: CGPoint(x: 50, y: 30))
        #expect(hit?.id == "A")

        // Move shape A down by 100: txt-A follows, arr-AB re-anchors to new A border
        store.moveElements(ids: ["A"], dx: 0, dy: 100)

        let movedA = try #require(store.document.element(withID: "A"))
        let movedTxtA = try #require(store.document.element(withID: "txt-A"))
        let movedArrow = try #require(store.document.element(withID: "arr-AB"))
        #expect(abs(movedA.y - 100) < 1e-6)
        #expect(abs(movedTxtA.y - 120) < 1e-6)

        let expectedStart = ElementGeometry.anchorPoint(for: movedA, toward: CGPoint(x: 350, y: 30))
        #expect(abs(movedArrow.x - Double(expectedStart.x)) < 1e-4)
        #expect(abs(movedArrow.y - Double(expectedStart.y)) < 1e-4)

        // Resize shape A: txt-A recenters inside new bounds
        store.resizeElement(id: "A", newBounds: CGRect(x: 0, y: 100, width: 200, height: 100))
        let resizedTxtA = try #require(store.document.element(withID: "txt-A"))
        #expect(abs(resizedTxtA.x - (100.0 - resizedTxtA.width * 0.5)) < 1e-4)
        #expect(abs(resizedTxtA.y - (150.0 - resizedTxtA.height * 0.5)) < 1e-4)

        // Delete shape A: txt-A soft-deleted and arr-AB startBinding cleared
        store.deleteElements(ids: ["A"])
        #expect(try #require(store.document.element(withID: "A")).isDeleted)
        #expect(try #require(store.document.element(withID: "txt-A")).isDeleted)
        #expect(try #require(store.document.element(withID: "arr-AB")).startBinding == nil)
        #expect(try #require(store.document.element(withID: "arr-AB")).endBinding?.elementId == "B")

        // Undo restores A, txt-A, and startBinding
        store.undo()
        #expect(!(try #require(store.document.element(withID: "A")).isDeleted))
        #expect(!(try #require(store.document.element(withID: "txt-A")).isDeleted))
        #expect(try #require(store.document.element(withID: "arr-AB")).startBinding?.elementId == "A")
    }

    @MainActor
    @Test("SceneStore applyRemoteDocument preserves viewport and intersects selection")
    func sceneStoreApplyRemoteDocumentPreservesViewport() {
        let store = SceneStore()
        store.camera = CanvasCamera(scrollX: 250, scrollY: -120, zoom: 1.75)
        store.addElement(ExcalidrawElement.makeRectangle(id: "keep", x: 0, y: 0, width: 80, height: 40), select: true)

        let remote = ExcalidrawDocument(
            elements: [
                ExcalidrawElement.makeRectangle(id: "keep", x: 10, y: 10, width: 80, height: 40),
                ExcalidrawElement.makeEllipse(id: "new-from-mcp", x: 200, y: 50, width: 90, height: 90)
            ],
            appState: ExcalidrawAppState(viewBackgroundColor: "#f8f9fa", scrollX: 0, scrollY: 0, zoom: AppStateZoom(value: 1.0))
        )

        store.applyRemoteDocument(remote, preserveViewport: true)
        #expect(store.camera.scrollX == 250)
        #expect(store.camera.scrollY == -120)
        #expect(store.camera.zoom == 1.75)
        #expect(store.selectedElementIDs == ["keep"])
        #expect(store.document.elements.count == 2)
        #expect(!store.isDirty)
    }

    @MainActor
    @Test("SceneStore copy, cut, paste remaps bound labels/arrows and supports plain text paste")
    func sceneStoreCopyCutPasteShapesAndText() throws {
        let store = SceneStore()
        var boxA = ExcalidrawElement.makeRectangle(id: "A", x: 0, y: 0, width: 120, height: 60)
        boxA.boundElements = [
            BoundElement(id: "txt-A", type: "text"),
            BoundElement(id: "arr-AB", type: "arrow")
        ]
        let txtA = ExcalidrawElement.makeText(id: "txt-A", text: "Service A", x: 20, y: 20, containerId: "A")
        var boxB = ExcalidrawElement.makeRectangle(id: "B", x: 240, y: 0, width: 120, height: 60)
        boxB.boundElements = [BoundElement(id: "arr-AB", type: "arrow")]
        let arrAB = ExcalidrawElement.makeArrow(
            id: "arr-AB",
            x: 126,
            y: 30,
            points: [[0, 0], [108, 0]],
            startBinding: ElementBinding(elementId: "A", focus: 0, gap: 6),
            endBinding: ElementBinding(elementId: "B", focus: 0, gap: 6)
        )
        store.addElements([boxA, txtA, boxB, arrAB], select: false)
        store.selectedElementIDs = ["A", "B"]

        // Copy both boxes -> includes bound label txt-A AND connecting arrow arr-AB in portable JSON.
        let jsonData = try #require(store.encodeSelectedElementsToClipboardJSON())
        let decoded = try #require(SceneStore.decodeClipboardPayload(from: jsonData))
        #expect(decoded.type == "excalidraw/clipboard")
        #expect(decoded.elements.count == 4)

        // Paste centered at (500, 400) -> all IDs remapped, bindings preserved internally, top-level selected.
        let pasted = store.pasteClipboardPayload(decoded, at: CGPoint(x: 500, y: 400))
        #expect(pasted.count == 4)
        let originalIDs: Set<String> = ["A", "txt-A", "B", "arr-AB"]
        for el in pasted {
            #expect(!originalIDs.contains(el.id))
        }
        let pastedRects = pasted.filter { $0.type == .rectangle }
        let pastedText = try #require(pasted.first(where: { $0.type == .text }))
        let pastedArrow = try #require(pasted.first(where: { $0.type == .arrow }))
        #expect(pastedRects.count == 2)
        #expect(pastedRects.contains(where: { $0.id == pastedText.containerId }))
        #expect(pastedRects.contains(where: { $0.id == pastedArrow.startBinding?.elementId }))
        #expect(pastedRects.contains(where: { $0.id == pastedArrow.endBinding?.elementId }))
        #expect(store.selectedElementIDs == Set([pastedRects[0].id, pastedRects[1].id, pastedArrow.id]))

        // Cut removes newly pasted elements cleanly in one undoable step.
        let cutData = try #require(store.cutSelectedElementsToClipboardJSON())
        #expect(SceneStore.decodeClipboardPayload(from: cutData)?.elements.count == 4)
        #expect(store.document.activeElements.count == 4) // only originals remain

        // Undo restores the cut elements.
        store.undo()
        #expect(store.document.activeElements.count == 8)

        // Plain-text paste creates a new standalone text element centered at target point.
        let pastedPlain = try #require(store.pastePlainText("Hello\nWorld", at: CGPoint(x: 300, y: 200)))
        #expect(pastedPlain.type == .text)
        #expect(pastedPlain.text == "Hello\nWorld")
        #expect(abs((pastedPlain.x + pastedPlain.width * 0.5) - 300.0) < 1e-4)
        #expect(abs((pastedPlain.y + pastedPlain.height * 0.5) - 200.0) < 1e-4)
        #expect(store.selectedElementIDs == [pastedPlain.id])
    }

    // MARK: - 7. Memory & Latency Optimizations (Packed Points, Spatial Hash Grid, Diff Undo)

    @Test("Contiguous packedPoints JSON parity and O(1) SpatialElementIndex hit-test/marquee parity")
    func packedPointsAndSpatialElementIndexParity() throws {
        var line = ExcalidrawElement.makeArrow(
            id: "arr-packed",
            x: 12.5,
            y: -24.0,
            points: [[0, 0], [45.5, 18.25], [120.0, -10.5]]
        )
        #expect(line.packedPoints?.count == 3)
        #expect(line.packedPoints?[1].x == 45.5)
        #expect(line.packedPoints?[1].y == 18.25)

        line.points = [[0, 0], [80, 40]]
        #expect(line.packedPoints?.count == 2)
        #expect(line.packedPoints?[1].x == 80)

        let data = try JSONEncoder().encode(line)
        let decoded = try JSONDecoder().decode(ExcalidrawElement.self, from: data)
        #expect(decoded.packedPoints == line.packedPoints)
        #expect(decoded.points == [[0, 0], [80, 40]])

        // Build a 200-element multi-quadrant board including an oversized background frame.
        var elements: [ExcalidrawElement] = [
            ExcalidrawElement.makeFrame(id: "huge-frame", name: "System", x: -2000, y: -2000, width: 6000, height: 6000)
        ]
        for i in 0..<200 {
            let col = i % 20
            let row = i / 20
            let x = Double(col * 180 - 1500)
            let y = Double(row * 140 - 700)
            switch i % 3 {
            case 0:
                elements.append(
                    ExcalidrawElement.makeRectangle(
                        id: "el-\(i)",
                        x: x,
                        y: y,
                        width: 110,
                        height: 70,
                        backgroundColor: "#e7f5ff"
                    )
                )
            case 1:
                elements.append(
                    ExcalidrawElement.makeDiamond(
                        id: "el-\(i)",
                        x: x,
                        y: y,
                        width: 110,
                        height: 80,
                        backgroundColor: "#fff4e6"
                    )
                )
            default:
                elements.append(
                    ExcalidrawElement.makeArrow(
                        id: "el-\(i)",
                        x: x,
                        y: y,
                        points: [[0, 0], [95, 55]]
                    )
                )
            }
        }

        let index = SpatialElementIndex(elements: elements)
        #expect(index.activeElements.count == 201)

        // Probe 40 points across the board and verify 100% parity with linear hitTestTopElement.
        for s in 0..<40 {
            let probe = CGPoint(x: Double(s * 97 - 1600), y: Double((s * 73) % 1500 - 750))
            let expected = ElementGeometry.hitTestTopElement(at: probe, in: elements, tolerance: 8.0)
            let actual = index.hitTestTopElement(at: probe, tolerance: 8.0)
            #expect(actual?.id == expected?.id)
        }

        let marquee = CGRect(x: -400, y: -200, width: 650, height: 420)
        let indexMarqueeIDs = index.topLevelElementIDs(intersecting: marquee)
        var bruteForceIDs: Set<String> = []
        for el in elements where !el.isDeleted && el.containerId == nil {
            if marquee.intersects(ElementGeometry.rotatedBoundingBox(of: el)) {
                bruteForceIDs.insert(el.id)
            }
        }
        #expect(indexMarqueeIDs == bruteForceIDs)
        #expect(!indexMarqueeIDs.isEmpty)
    }

    @MainActor
    @Test("SceneStore element-level diff undo stack stores O(changed) elements instead of full document copies")
    func diffBasedUndoHistoryAndSharedAssetPool() throws {
        var initialElements: [ExcalidrawElement] = []
        for i in 0..<100 {
            initialElements.append(
                ExcalidrawElement.makeRectangle(
                    id: "box-\(i)",
                    x: Double(i * 20),
                    y: 0,
                    width: 40,
                    height: 40
                )
            )
        }
        initialElements.append(
            ExcalidrawElement(id: "img-node", type: .image, x: 0, y: 80, width: 120, height: 90, fileId: "asset-heavy")
        )
        let heavyFile = ExcalidrawBinaryFile(
            id: "asset-heavy",
            mimeType: "image/png",
            dataURL: "data:image/png;base64," + String(repeating: "QUJD", count: 1024),
            created: 1700000000
        )
        let store = SceneStore(
            document: ExcalidrawDocument(elements: initialElements, files: ["asset-heavy": heavyFile]),
            maxHistoryCount: 100
        )

        // Perform 50 single-shape edits on a 101-element board.
        for _ in 0..<50 {
            store.moveElements(ids: ["box-0"], dx: 3.0, dy: 2.0, recordHistory: true)
        }
        #expect(abs((store.document.element(withID: "box-0")?.x ?? 0) - 150.0) < 1e-6)
        #expect(abs((store.document.element(withID: "box-0")?.y ?? 0) - 100.0) < 1e-6)

        // Compacted diff undo stack must store only 1 element per step (50 total), NOT 50 * 101 = 5,050!
        #expect(store.undoHistoryStoredElementCount == 50)

        // Undo all 50 edits -> exact original position & binary asset preserved.
        for _ in 0..<50 {
            store.undo()
        }
        #expect(!store.canUndo)
        #expect(abs(store.document.element(withID: "box-0")?.x ?? -1) < 1e-6)
        #expect(abs(store.document.element(withID: "box-0")?.y ?? -1) < 1e-6)
        #expect(store.document.files["asset-heavy"]?.dataURL == heavyFile.dataURL)

        // Redo 20 steps -> exact intermediate state restored.
        for _ in 0..<20 {
            store.redo()
        }
        #expect(abs((store.document.element(withID: "box-0")?.x ?? 0) - 60.0) < 1e-6)
        #expect(abs((store.document.element(withID: "box-0")?.y ?? 0) - 40.0) < 1e-6)
    }

    @MainActor
    @Test("Multi-point line creation, straight-to-curve conversion, curve hit-testing, and point removal")
    func multiPointLineCurveConversionAndControlPointEditing() throws {
        let store = SceneStore()
        let straightLine = ExcalidrawElement.makeLine(
            id: "line-1",
            x: 0,
            y: 100,
            points: [[0, 0], [200, 0]],
            roundness: nil
        )
        store.addElement(straightLine, select: true)
        #expect(!ElementGeometry.isCurvedLinear(straightLine))

        // 1. Converting a 2-point straight line to `.curved` inserts a visible curved midpoint bend automatically.
        store.setLinearStyle(ids: ["line-1"], style: .curved)
        let curved = try #require(store.document.element(withID: "line-1"))
        #expect(ElementGeometry.isCurvedLinear(curved))
        #expect(curved.roundness == .proportional)
        #expect(curved.packedPoints?.count == 3)

        let curvedPts = ElementGeometry.linearScenePoints(of: curved)
        #expect(curvedPts.count == 3)
        // Curved arch bows away from y = 100, so hit-testing hits the arch apex and misses the old chord midpoint.
        #expect(abs(curvedPts[1].y - 100.0) >= 20.0)
        #expect(ElementGeometry.hitTest(point: curvedPts[1], element: curved, tolerance: 6.0))
        #expect(!ElementGeometry.hitTest(point: CGPoint(x: 100, y: 100), element: curved, tolerance: 4.0))

        // Segment midpoints sit on the Catmull-Rom curve (2 segments for 3 control points).
        let mids = ElementGeometry.linearSegmentMidpoints(of: curved)
        #expect(mids.count == 2)
        for m in mids {
            #expect(ElementGeometry.hitTest(point: m, element: curved, tolerance: 6.0))
        }

        // 2. Insert a 4th control point along segment 1.
        let insertedIdx = store.insertLinearControlPoint(
            id: "line-1",
            afterSegmentIndex: 1,
            at: CGPoint(x: 160, y: 145)
        )
        #expect(insertedIdx == 2)
        #expect(store.document.element(withID: "line-1")?.packedPoints?.count == 4)

        // 3. Switch to `.sharp` -> keeps all 4 points as crisp angular polyline.
        store.setLinearStyle(ids: ["line-1"], style: .sharp)
        let sharp = try #require(store.document.element(withID: "line-1"))
        #expect(sharp.packedPoints?.count == 4)
        #expect(sharp.roundness == nil)
        #expect(!ElementGeometry.isCurvedLinear(sharp))

        // 4. Remove interior bend points down to 2, refusing to remove below 2 points.
        #expect(store.removeLinearControlPoint(id: "line-1", at: 1))
        #expect(store.document.element(withID: "line-1")?.packedPoints?.count == 3)
        #expect(store.removeLinearControlPoint(id: "line-1", at: 1))
        #expect(store.document.element(withID: "line-1")?.packedPoints?.count == 2)
        #expect(!store.removeLinearControlPoint(id: "line-1", at: 0))

        // 5. Undo restores the 3-point state, and `.straight` flattens back to endpoints cleanly.
        store.undo()
        #expect(store.document.element(withID: "line-1")?.packedPoints?.count == 3)
        store.setLinearStyle(ids: ["line-1"], style: .straight)
        let flattened = try #require(store.document.element(withID: "line-1"))
        #expect(flattened.packedPoints?.count == 2)
        #expect(flattened.roundness == nil)
        #expect(abs(Double(ElementGeometry.linearScenePoints(of: flattened).last?.x ?? 0) - 200.0) < 1e-4)
    }
}
