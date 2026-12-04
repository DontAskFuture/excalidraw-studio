import Testing
import Foundation
import CoreGraphics
import ExcalidrawCore
@testable import ExcalidrawSync

// MARK: - Mock URLProtocol for RemoteStudioClient HTTP + SSE Tests

private final class MockStudioURLProtocol: URLProtocol, @unchecked Sendable {
    typealias RequestHandler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    private static var handlers: [String: RequestHandler] = [:]

    static func register(sessionKey: String, handler: @escaping RequestHandler) {
        lock.lock()
        handlers[sessionKey] = handler
        lock.unlock()
    }

    static func unregister(sessionKey: String) {
        lock.lock()
        handlers.removeValue(forKey: sessionKey)
        lock.unlock()
    }

    private static func handler(for request: URLRequest) -> RequestHandler? {
        guard let host = request.url?.host else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return handlers[host]
    }

    override class func canInit(with request: URLRequest) -> Bool {
        handler(for: request) != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let handler = Self.handler(for: request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            // URLProtocol may deliver body via httpBodyStream — normalize to httpBody.
            var normalizedReq = request
            if normalizedReq.httpBody == nil, let stream = normalizedReq.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buf, maxLength: buf.count)
                    if read > 0 {
                        data.append(buf, count: read)
                    } else {
                        break
                    }
                }
                normalizedReq.httpBody = data
            }

            let (response, data) = try handler(normalizedReq)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty {
                client?.urlProtocol(self, didLoad: data)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

// MARK: - Thread-safe Test Box

private final class LockedState<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) {
        self.value = value
    }

    func withLock<R>(_ body: (inout T) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}

private func withTempDir(_ label: String = #function, body: (URL) async throws -> Void) async throws {
    let safe = label.filter { $0.isLetter || $0.isNumber || $0 == "_" }
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("excalidraw-sync-test-\(safe)-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: url) }
    try await body(url)
}

private func makeMockSession(
    hostKey: String,
    handler: @escaping MockStudioURLProtocol.RequestHandler
) -> URLSession {
    MockStudioURLProtocol.register(sessionKey: hostKey, handler: handler)
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockStudioURLProtocol.self]
    return URLSession(configuration: config)
}

// MARK: - ExcalidrawSyncTests

@Suite("ExcalidrawSyncTests")
struct ExcalidrawSyncTests {

    // MARK: - 1. LocalFileWorkspaceStore Tests

    @Test("Bootstrap default workspace matches rust-server disk layout and schema")
    func localStoreBootstrapDefaultWorkspaceAndSchemaCompatibility() async throws {
        try await withTempDir { root in
            let store = LocalFileWorkspaceStore(rootURL: root)

            let projects = try await store.listProjects()
            #expect(projects.count == 1)
            let defaultProject = try #require(projects.first)
            #expect(defaultProject.slug == "default")
            #expect(defaultProject.name == "Default Workspace")
            #expect(defaultProject.scenes.map(\.slug) == ["architecture", "scratchpad"])

            // Verify exact disk layout matching rust-server/src/storage.rs
            let projectMetaPath = root.appendingPathComponent("projects/default/project.json")
            let archScenePath = root.appendingPathComponent("projects/default/scenes/architecture.excalidraw")
            let scratchPath = root.appendingPathComponent("projects/default/scenes/scratchpad.excalidraw")
            #expect(FileManager.default.fileExists(atPath: projectMetaPath.path))
            #expect(FileManager.default.fileExists(atPath: archScenePath.path))
            #expect(FileManager.default.fileExists(atPath: scratchPath.path))

            // Verify snake_case JSON keys in project.json for Rust interoperability
            let metaRaw = try String(contentsOf: projectMetaPath, encoding: .utf8)
            #expect(metaRaw.contains("\"created_at\""))
            #expect(metaRaw.contains("\"updated_at\""))

            // Verify bootstrapped architecture scene elements match rust-server
            let archDoc = try await store.getScene(project: "default", scene: "architecture")
            #expect(archDoc.type == "excalidraw")
            #expect(archDoc.version == 2)
            #expect(archDoc.elements.count == 11)
            #expect(archDoc.elements.contains(where: { $0.id == "box-browser" }))
            #expect(archDoc.elements.contains(where: { $0.id == "txt-codesync" && $0.containerId == "box-codesync" }))

            // Verify deleting the last project does not resurrect bootstrap on subsequent listProjects
            try await store.deleteProject(slug: "default")
            let afterDelete = try await store.listProjects()
            #expect(afterDelete.isEmpty)
        }
    }

    @Test("Slugify, validation, collision resolution, and atomic CRUD")
    func localStoreSlugifyValidationAndProjectSceneCRUD() async throws {
        #expect(LocalFileWorkspaceStore.slugify("Payments Redesign!") == "payments-redesign")
        #expect(LocalFileWorkspaceStore.slugify("   ***   ") == "untitled")
        #expect(LocalFileWorkspaceStore.slugify("A__B  C") == "a-b-c")

        try await withTempDir { root in
            let store = LocalFileWorkspaceStore(rootURL: root, autoBootstrap: false)

            // Create projects with collision resolution
            let p1 = try await store.createProject(name: "Payments Redesign")
            let p2 = try await store.createProject(name: "Payments Redesign")
            #expect(p1.slug == "payments-redesign")
            #expect(p2.slug == "payments-redesign-2")

            // Rename project
            let renamed = try await store.renameProject(slug: p1.slug, name: "Payments v2")
            #expect(renamed.name == "Payments v2")
            #expect(renamed.slug == "payments-redesign")

            // Create scene + verify no leftover atomic .tmp files
            let s1 = try await store.createScene(project: p1.slug, name: "Checkout Flow")
            let s2 = try await store.createScene(project: p1.slug, name: "Checkout Flow")
            #expect(s1.slug == "checkout-flow")
            #expect(s2.slug == "checkout-flow-2")

            let sceneDirEntries = try FileManager.default.contentsOfDirectory(
                atPath: store.scenesDirURL(p1.slug).path
            )
            #expect(!sceneDirEntries.contains(where: { $0.contains(".tmp.") }))

            // Invalid slug throws typed error
            do {
                _ = try await store.getScene(project: "../escape", scene: "checkout-flow")
                Issue.record("Expected invalidSlug error")
            } catch let error as WorkspaceError {
                if case .invalidSlug = error {
                    // expected
                } else {
                    Issue.record("Unexpected error: \(error)")
                }
            }

            // Delete scene cleans up disk files
            try await store.deleteScene(project: p1.slug, scene: s2.slug)
            #expect(!FileManager.default.fileExists(atPath: store.sceneFileURL(project: p1.slug, scene: s2.slug).path))
        }
    }

    @Test("Asset hydration and cross-project scene move with collision handling")
    func localStoreAssetHydrationAndMoveAcrossProjects() async throws {
        try await withTempDir { root in
            let store = LocalFileWorkspaceStore(rootURL: root, autoBootstrap: false)

            let alpha = try await store.createProject(name: "Project Alpha")
            let beta = try await store.createProject(name: "Project Beta")
            let scene = try await store.createScene(project: alpha.slug, name: "Service Map")

            // Save binary asset separately to assets/<id>.json
            let asset = ExcalidrawBinaryFile(
                id: "imgAsset_123",
                mimeType: "image/png",
                dataURL: "data:image/png;base64,iVBORw0KGgo=",
                created: 12345
            )
            try await store.saveAsset(project: alpha.slug, assetId: asset.id, file: asset)

            // Save scene referencing asset WITHOUT embedding it in `document.files` — saveScene hydrates it!
            let imgEl = ExcalidrawElement(
                id: "img-1",
                type: .image,
                x: 10,
                y: 20,
                width: 100,
                height: 100,
                fileId: "imgAsset_123"
            )
            let docToSave = ExcalidrawDocument(elements: [imgEl], files: [:])
            let saveRes = try await store.saveScene(
                project: alpha.slug,
                scene: scene.slug,
                document: docToSave,
                mermaid: "flowchart LR\n  A[\"Web\"] --> B[\"API\"]\n",
                plantuml: "@startuml\nA --> B\n@enduml\n"
            )
            #expect(saveRes.ok)
            #expect(saveRes.savedPath.hasSuffix("projects/project-alpha/scenes/service-map.excalidraw"))

            // Strip files from disk JSON manually to prove `getScene` also hydrates from `assets/<id>.json`
            let scenePath = store.sceneFileURL(project: alpha.slug, scene: scene.slug)
            let strippedDoc = ExcalidrawDocument(elements: [imgEl], files: [:])
            try JSONEncoder().encode(strippedDoc).write(to: scenePath)

            let hydrated = try await store.getScene(project: alpha.slug, scene: scene.slug)
            #expect(hydrated.files["imgAsset_123"]?.mimeType == "image/png")
            #expect(hydrated.files["imgAsset_123"]?.dataURL == "data:image/png;base64,iVBORw0KGgo=")

            // Move scene from alpha -> beta (with slug collision in beta!)
            _ = try await store.createScene(project: beta.slug, name: "Service Map")
            let moved = try await store.renameOrMoveScene(
                project: alpha.slug,
                scene: scene.slug,
                name: "Service Map Moved",
                targetProject: beta.slug
            )
            #expect(moved.project == beta.slug)
            #expect(moved.scene.slug == "service-map-2")
            #expect(moved.scene.name == "Service Map Moved")

            // Asset copied to beta, companion .mmd & .puml moved to beta
            #expect(FileManager.default.fileExists(atPath: store.assetFileURL(project: beta.slug, assetId: "imgAsset_123").path))
            #expect(FileManager.default.fileExists(atPath: store.mermaidFileURL(project: beta.slug, scene: "service-map-2").path))
            #expect(FileManager.default.fileExists(atPath: store.plantUMLFileURL(project: beta.slug, scene: "service-map-2").path))
            #expect(!FileManager.default.fileExists(atPath: store.sceneFileURL(project: alpha.slug, scene: scene.slug).path))

            let movedDoc = try await store.getScene(project: beta.slug, scene: "service-map-2")
            #expect(movedDoc.files["imgAsset_123"]?.id == "imgAsset_123")
        }
    }

    @Test("External .mmd/.puml mtime change detection and local live events")
    func localStoreExternalCodeChangeDetectionAndLiveEvents() async throws {
        try await withTempDir { root in
            let store = LocalFileWorkspaceStore(rootURL: root)
            _ = try await store.listProjects()

            // Subscribe to local events before mutating
            let stream = store.liveEvents()
            let collectTask = Task<[StudioLiveEvent], Never> {
                var events: [StudioLiveEvent] = []
                for await ev in stream {
                    events.append(ev)
                    if events.count >= 2 { break }
                }
                return events
            }

            let initialMmd = "flowchart LR\n  A[\"Browser\"] --> B[\"Rust API\"]\n"
            let initialPuml = "@startuml\nA --> B\n@enduml\n"
            _ = try await store.saveScene(
                project: "default",
                scene: "scratchpad",
                document: ExcalidrawDocument.empty(),
                mermaid: initialMmd,
                plantuml: initialPuml
            )

            // Immediately after saveScene, externalChange must be nil
            let initialCode = try await store.getSceneCode(project: "default", scene: "scratchpad")
            #expect(initialCode.mermaid == initialMmd)
            #expect(initialCode.plantuml == initialPuml)
            #expect(initialCode.externalChange == nil)

            // Saving companion code via saveSceneCode backdates .excalidraw by 2s -> externalChange detected immediately
            let updatedMmd = "flowchart LR\n  A[\"Browser\"] --> C[\"Cache\"]\n"
            let codeSave = try await store.saveSceneCode(
                project: "default",
                scene: "scratchpad",
                mermaid: updatedMmd,
                plantuml: nil
            )
            #expect(codeSave.ok)
            let afterCodeSave = try await store.getSceneCode(project: "default", scene: "scratchpad")
            #expect(afterCodeSave.mermaid == updatedMmd)
            #expect(afterCodeSave.externalChange == "mermaid")

            // Simulate external editor updating .puml strictly newer than .mmd and .excalidraw (> 1.2s)
            let pumlURL = store.plantUMLFileURL(project: "default", scene: "scratchpad")
            let updatedPuml = "@startuml\nA --> D\n@enduml\n"
            try Data(updatedPuml.utf8).write(to: pumlURL)
            let futureDate = Date().addingTimeInterval(5.0)
            try FileManager.default.setAttributes([.modificationDate: futureDate], ofItemAtPath: pumlURL.path)

            let afterExternalPuml = try await store.getSceneCode(project: "default", scene: "scratchpad")
            #expect(afterExternalPuml.plantuml == updatedPuml)
            #expect(afterExternalPuml.externalChange == "plantuml")

            let received = await collectTask.value
            #expect(received.map(\.kind) == ["scene_updated", "scene_code_updated"])
        }
    }

    @Test("NSFileCoordinator coordinated read and write round-trip")
    func coordinatedFileIOReadWrite() async throws {
        try await withTempDir { dir in
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let fileURL = dir.appendingPathComponent("coordinated.txt")
            let io = CoordinatedFileIO()

            try io.coordinatedWrite(at: fileURL) { target in
                try Data("hello iCloud".utf8).write(to: target)
            }
            let readBack = try io.coordinatedRead(at: fileURL) { src in
                try String(contentsOf: src, encoding: .utf8)
            }
            #expect(readBack == "hello iCloud")
        }
    }

    // MARK: - 2. SSEParser & RemoteStudioClient Tests

    @Test("SSEParser handles chunked UTF-8 frames, keepalive comments, and own-client echo filtering")
    func sseParserChunkedFramesUTF8KeepaliveAndEchoFiltering() throws {
        var parser = SSEParser()

        let evOwn = StudioLiveEvent(
            eventId: "1-100-1",
            kind: "scene_updated",
            project: "default",
            scene: "architecture",
            source: "api",
            clientId: "ios-self",
            updatedAt: 100
        )
        let evMcp = StudioLiveEvent(
            eventId: "1-101-2",
            kind: "scene_updated",
            project: "default",
            scene: "architecture",
            source: "mcp",
            clientId: nil,
            updatedAt: 101
        )
        let evOther = StudioLiveEvent(
            eventId: "1-102-3",
            kind: "scene_code_updated",
            project: "default",
            scene: "日本語-scene",
            source: "api",
            clientId: "web-tab-9",
            updatedAt: 102
        )

        let ownJSON = String(decoding: try JSONEncoder().encode(evOwn), as: UTF8.self)
        let mcpJSON = String(decoding: try JSONEncoder().encode(evMcp), as: UTF8.self)
        let otherJSON = String(decoding: try JSONEncoder().encode(evOther), as: UTF8.self)

        // Build raw SSE stream mixing CRLF, LF, keepalive comments, ignored event type, and UTF-8 bytes
        let streamText =
            ": ping\r\n\r\n"
            + "event: studio\r\nid: 1\r\ndata: \(ownJSON)\r\n\r\n"
            + ": keepalive comment\n\n"
            + "event: other_channel\ndata: {\"ignored\":true}\n\n"
            + "event: studio\ndata: \(mcpJSON)\n\n"
            + "event: studio\nretry: 3000\ndata: \(otherJSON)\n\n"

        // Feed in tiny 3-byte chunks to split multi-byte UTF-8 characters and \r\n boundaries!
        let bytes = Array(streamText.utf8)
        var frames: [SSEFrame] = []
        var offset = 0
        while offset < bytes.count {
            let end = min(offset + 3, bytes.count)
            frames.append(contentsOf: parser.feed(Data(bytes[offset..<end])))
            offset = end
        }

        #expect(frames.count == 4)
        #expect(frames[0].event == "studio")
        #expect(frames[0].id == "1")
        #expect(frames[3].retry == 3000)

        let decodedEvents = frames.compactMap {
            SSEParser.decodeStudioEvent(from: $0, ignoringClientId: "ios-self")
        }
        // Own-client event and `other_channel` event must be filtered out; MCP + web-tab remain.
        #expect(decodedEvents.count == 2)
        #expect(decodedEvents[0] == evMcp)
        #expect(decodedEvents[1] == evOther)
    }

    @Test("RemoteStudioClient full REST CRUD, asset upload dedupe, and X-Studio-Client-Id header")
    func remoteStudioClientFullRESTCRUDAndClientHeader() async throws {
        let hostKey = "mock-rest-\(UUID().uuidString.lowercased()).local"
        defer { MockStudioURLProtocol.unregister(sessionKey: hostKey) }

        let seenHeaders = LockedState<[String]>([])
        let uploadedAssets = LockedState<[String]>([])
        let savedPayloadCount = LockedState<Int>(0)

        let session = makeMockSession(hostKey: hostKey) { req in
            let url = req.url!
            let path = url.path
            let method = req.httpMethod ?? "GET"

            if let cid = req.value(forHTTPHeaderField: "X-Studio-Client-Id") {
                seenHeaders.withLock { $0.append(cid) }
            }

            func jsonResponse(_ obj: Any, status: Int = 200) throws -> (HTTPURLResponse, Data) {
                let data = try JSONSerialization.data(withJSONObject: obj)
                let resp = HTTPURLResponse(
                    url: url,
                    statusCode: status,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (resp, data)
            }

            switch (method, path) {
            case ("GET", "/api/projects"):
                return try jsonResponse([
                    "data_dir": "/tmp/studio",
                    "default_data_dir": "/tmp/studio",
                    "is_custom_data_dir": false,
                    "projects": [[
                        "slug": "default",
                        "name": "Default Workspace",
                        "created_at": 1000,
                        "updated_at": 1000,
                        "scenes": [[
                            "slug": "architecture",
                            "name": "System Architecture",
                            "updated_at": 1000
                        ]]
                    ]]
                ])
            case ("POST", "/api/projects"):
                return try jsonResponse([
                    "slug": "mobile-app",
                    "name": "Mobile App",
                    "created_at": 1001,
                    "updated_at": 1001,
                    "scenes": []
                ])
            case ("PATCH", "/api/projects/mobile-app"):
                return try jsonResponse([
                    "slug": "mobile-app",
                    "name": "iOS Studio",
                    "created_at": 1001,
                    "updated_at": 1002,
                    "scenes": []
                ])
            case ("POST", "/api/projects/mobile-app/scenes"):
                return try jsonResponse([
                    "slug": "canvas-flow",
                    "name": "Canvas Flow",
                    "updated_at": 1003
                ])
            case ("PUT", "/api/projects/mobile-app/assets/img_1"):
                uploadedAssets.withLock { $0.append("img_1") }
                return try jsonResponse(["ok": true])
            case ("PUT", "/api/projects/mobile-app/scenes/canvas-flow"):
                if let body = req.httpBody, !body.isEmpty {
                    savedPayloadCount.withLock { $0 += 1 }
                }
                return try jsonResponse([
                    "ok": true,
                    "updated_at": 1004,
                    "saved_path": "/tmp/studio/projects/mobile-app/scenes/canvas-flow.excalidraw"
                ])
            case ("GET", "/api/projects/mobile-app/scenes/canvas-flow"):
                return try jsonResponse([
                    "type": "excalidraw",
                    "version": 2,
                    "source": "http://localhost:3001",
                    "elements": [[
                        "id": "r1",
                        "type": "rectangle",
                        "x": 10,
                        "y": 20,
                        "width": 120,
                        "height": 60
                    ]],
                    "appState": ["viewBackgroundColor": "#ffffff"],
                    "files": [:]
                ])
            case ("GET", "/api/projects/mobile-app/scenes/canvas-flow/code"):
                return try jsonResponse([
                    "mermaid": "flowchart LR\n  A --> B\n",
                    "plantuml": "@startuml\nA --> B\n@enduml\n",
                    "mmd_path": "/tmp/studio/projects/mobile-app/scenes/canvas-flow.mmd",
                    "puml_path": "/tmp/studio/projects/mobile-app/scenes/canvas-flow.puml",
                    "external_change": "mermaid"
                ])
            case ("PUT", "/api/projects/mobile-app/scenes/canvas-flow/code"):
                return try jsonResponse([
                    "ok": true,
                    "mmd_path": "/tmp/studio/projects/mobile-app/scenes/canvas-flow.mmd",
                    "puml_path": "/tmp/studio/projects/mobile-app/scenes/canvas-flow.puml"
                ])
            case ("PATCH", "/api/projects/mobile-app/scenes/canvas-flow"):
                return try jsonResponse([
                    "project": "default",
                    "scene": [
                        "slug": "canvas-flow",
                        "name": "Canvas Flow v2",
                        "updated_at": 1005
                    ]
                ])
            case ("DELETE", "/api/projects/default/scenes/canvas-flow"),
                 ("DELETE", "/api/projects/mobile-app"):
                let resp = HTTPURLResponse(url: url, statusCode: 204, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (resp, Data())
            case ("GET", "/api/storage/config"):
                return try jsonResponse([
                    "data_dir": "/tmp/studio",
                    "default_data_dir": "/tmp/studio",
                    "is_custom_data_dir": false
                ])
            default:
                return try jsonResponse(["error": "Not found: \(method) \(path)"], status: 404)
            }
        }

        let client = RemoteStudioClient(
            baseURL: URL(string: "http://\(hostKey):3001/")!,
            clientId: "ios-test-client-42",
            session: session
        )

        let projects = try await client.listProjects()
        #expect(projects.first?.slug == "default")

        let created = try await client.createProject(name: "Mobile App")
        #expect(created.slug == "mobile-app")

        let renamed = try await client.renameProject(slug: "mobile-app", name: "iOS Studio")
        #expect(renamed.name == "iOS Studio")

        let sceneMeta = try await client.createScene(project: "mobile-app", name: "Canvas Flow")
        #expect(sceneMeta.slug == "canvas-flow")

        let docWithAsset = ExcalidrawDocument(
            elements: [ExcalidrawElement(id: "img1", type: .image, width: 64, height: 64, fileId: "img_1")],
            files: ["img_1": ExcalidrawBinaryFile(id: "img_1", mimeType: "image/png", dataURL: "data:image/png;base64,AA==")]
        )
        let save1 = try await client.saveScene(project: "mobile-app", scene: "canvas-flow", document: docWithAsset)
        let save2 = try await client.saveScene(project: "mobile-app", scene: "canvas-flow", document: docWithAsset)
        #expect(save1.ok && save2.ok)
        // Asset should be uploaded once and deduplicated on second save!
        #expect(uploadedAssets.withLock { $0 } == ["img_1"])
        #expect(savedPayloadCount.withLock { $0 } == 2)

        let fetchedDoc = try await client.getScene(project: "mobile-app", scene: "canvas-flow")
        #expect(fetchedDoc.elements.first?.id == "r1")

        let codeDoc = try await client.getSceneCode(project: "mobile-app", scene: "canvas-flow")
        #expect(codeDoc.externalChange == "mermaid")

        let savedCode = try await client.saveSceneCode(project: "mobile-app", scene: "canvas-flow", mermaid: "flowchart TB\n  A --> B\n")
        #expect(savedCode.ok)

        let moved = try await client.renameOrMoveScene(project: "mobile-app", scene: "canvas-flow", name: "Canvas Flow v2", targetProject: "default")
        #expect(moved.project == "default")
        #expect(moved.scene.name == "Canvas Flow v2")

        try await client.deleteScene(project: "default", scene: "canvas-flow")
        try await client.deleteProject(slug: "mobile-app")

        let cfg = try await client.testConnection()
        #expect(cfg.dataDir == "/tmp/studio")

        // Verify 404 maps to WorkspaceError.notFound
        do {
            _ = try await client.getScene(project: "missing", scene: "nope")
            Issue.record("Expected notFound error")
        } catch let err as WorkspaceError {
            if case .notFound = err {
                // expected
            } else {
                Issue.record("Unexpected error: \(err)")
            }
        }

        // Verify X-Studio-Client-Id header sent on every single request
        let headers = seenHeaders.withLock { $0 }
        #expect(headers.count >= 12)
        #expect(headers.allSatisfy { $0 == "ios-test-client-42" })
    }

    @Test("RemoteStudioClient SSE live stream filters own echoes and reconnects with backoff")
    func remoteStudioClientSSELiveStreamEchoFilterAndReconnect() async throws {
        let hostKey = "mock-sse-\(UUID().uuidString.lowercased()).local"
        defer { MockStudioURLProtocol.unregister(sessionKey: hostKey) }

        let requestCount = LockedState<Int>(0)
        let session = makeMockSession(hostKey: hostKey) { req in
            let url = req.url!
            let attempt = requestCount.withLock { count -> Int in
                count += 1
                return count
            }

            let resp = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!

            if attempt == 1 {
                // First connection sends keepalive, own echo (filtered), and 1 MCP event, then closes.
                let body =
                    ": ping\n\n"
                    + "event: studio\ndata: {\"event_id\":\"e1\",\"kind\":\"scene_updated\",\"project\":\"default\",\"scene\":\"arch\",\"source\":\"api\",\"client_id\":\"ios-me\",\"updated_at\":1}\n\n"
                    + "event: studio\ndata: {\"event_id\":\"e2\",\"kind\":\"scene_updated\",\"project\":\"default\",\"scene\":\"arch\",\"source\":\"mcp\",\"client_id\":null,\"updated_at\":2}\n\n"
                return (resp, Data(body.utf8))
            } else {
                // Second connection (after automatic backoff reconnect) sends another remote event.
                let body =
                    "event: studio\ndata: {\"event_id\":\"e3\",\"kind\":\"projects_changed\",\"project\":\"p2\",\"scene\":null,\"source\":\"api\",\"client_id\":\"mac-web\",\"updated_at\":3}\n\n"
                return (resp, Data(body.utf8))
            }
        }

        let client = RemoteStudioClient(
            baseURL: URL(string: "http://\(hostKey):3001")!,
            clientId: "ios-me",
            session: session,
            initialReconnectDelay: 0.02,
            maxReconnectDelay: 0.05
        )

        var received: [StudioLiveEvent] = []
        let stream = client.liveEvents()
        for await event in stream {
            received.append(event)
            if received.count == 2 {
                break
            }
        }

        #expect(received.map(\.eventId) == ["e2", "e3"])
        #expect(received[0].source == "mcp")
        #expect(received[1].kind == "projects_changed")
        #expect(requestCount.withLock { $0 } >= 2)
    }

    // MARK: - 3. DiagramCodeBridge Tests

    @Test("Mermaid flowchart -> Excalidraw elements (non-overlapping) -> Mermaid & PlantUML round-trip")
    func mermaidFlowchartRoundTripAndNonOverlappingLayout() throws {
        let mermaid = """
        flowchart LR
          Client["Web Client"] -->|HTTPS| API("API Gateway")
          API --> Auth{"Valid Token?"}
          Auth -.->|yes| DB[("Orders DB")]
          style API fill:#fff4e6,stroke:#e67700
        """

        let result = try DiagramCodeBridge.mermaidToExcalidraw(mermaid)
        guard case .flowchart(let parsed) = result.model else {
            Issue.record("Expected flowchart model")
            return
        }
        #expect(parsed.direction == .lr)
        #expect(parsed.nodes.count == 4)
        #expect(parsed.edges.count == 3)

        let shapes = result.elements.filter {
            $0.type == .rectangle || $0.type == .ellipse || $0.type == .diamond
        }
        let arrows = result.elements.filter { $0.type == .arrow }
        let texts = result.elements.filter { $0.type == .text }
        #expect(shapes.count == 4)
        #expect(arrows.count == 3)
        #expect(texts.count == 6) // 4 node labels + 2 edge labels ("HTTPS", "yes")

        // Verify custom style preserved on API node
        let apiShape = try #require(shapes.first { $0.id == "API" })
        #expect(apiShape.backgroundColor == "#fff4e6")
        #expect(apiShape.strokeColor == "#e67700")

        // Verify Auth is diamond and arrows have proper start/end bindings
        let authShape = try #require(shapes.first { $0.id == "Auth" })
        #expect(authShape.type == .diamond)
        #expect(arrows.allSatisfy { $0.startBinding != nil && $0.endBinding != nil })

        // Verify zero pairwise overlaps among laid-out shapes
        for i in 0..<shapes.count {
            for j in (i + 1)..<shapes.count {
                let r1 = ElementGeometry.boundingBox(of: shapes[i])
                let r2 = ElementGeometry.boundingBox(of: shapes[j])
                #expect(!r1.intersects(r2), "Nodes \(shapes[i].id) and \(shapes[j].id) overlap")
            }
        }

        // Round-trip Excalidraw elements -> Mermaid & PlantUML
        let roundTripMermaid = DiagramCodeBridge.excalidrawToMermaid(result.elements)
        #expect(roundTripMermaid.contains("flowchart LR"))
        #expect(roundTripMermaid.contains("Client[\"Web Client\"]"))
        #expect(roundTripMermaid.contains("Auth{\"Valid Token?\"}"))
        #expect(roundTripMermaid.contains("DB[(\"Orders DB\")]"))
        #expect(roundTripMermaid.contains("-.->|\"yes\"|"))
        #expect(roundTripMermaid.contains("style API fill:#fff4e6,stroke:#e67700"))

        let roundTripPlantUML = DiagramCodeBridge.excalidrawToPlantUML(result.elements)
        #expect(roundTripPlantUML.contains("@startuml"))
        #expect(roundTripPlantUML.contains("left to right direction"))
        #expect(roundTripPlantUML.contains("hexagon \"Valid Token?\" as Auth"))
        #expect(roundTripPlantUML.contains("database \"Orders DB\" as DB"))
        #expect(roundTripPlantUML.contains("Auth ..> DB : yes"))
        #expect(roundTripPlantUML.contains("@enduml"))
    }

    @Test("PlantUML with packages -> Excalidraw -> Mermaid & PlantUML preserves freedraw ink")
    func plantUMLWithPackagesRoundTripAndFreedrawPreservation() throws {
        let puml = """
        @startuml
        left to right direction
        package "Backend Tier" as backend {
          rectangle "Auth Check" as auth #e7f5ff
          database "Postgres DB" as db
        }
        usecase "Browser UI" as ui
        ui ..> auth : HTTPS
        auth --> db : SQL
        @enduml
        """

        let existingSketch = ExcalidrawElement(
            id: "pencil-stroke-1",
            type: .freedraw,
            x: 10,
            y: 10,
            width: 40,
            height: 20,
            points: [[0, 0], [40, 20]],
            pressures: [0.5, 0.7]
        )

        let converted = try DiagramCodeBridge.plantUMLToExcalidraw(puml, existingElements: [existingSketch])
        guard case .flowchart(let graph) = converted.model else {
            Issue.record("Expected flowchart")
            return
        }
        #expect(graph.direction == .lr)
        #expect(graph.subgraphs.count == 1)
        #expect(graph.subgraphs[0].id == "backend")
        #expect(graph.nodes.count == 3)
        #expect(graph.edges.count == 2)

        // Freedraw element preserved alongside frame + shapes + arrows
        #expect(converted.elements.contains(where: { $0.id == "pencil-stroke-1" && $0.type == .freedraw }))
        #expect(converted.elements.contains(where: { $0.id == "backend" && $0.type == .frame }))

        let backToPuml = DiagramCodeBridge.excalidrawToPlantUML(converted.elements)
        #expect(backToPuml.contains("package \"Backend Tier\" as backend {"))
        #expect(backToPuml.contains("database \"Postgres DB\" as db"))
        #expect(backToPuml.contains("usecase \"Browser UI\" as ui"))
        #expect(backToPuml.contains("ui ..> auth : HTTPS"))

        let backToMermaid = DiagramCodeBridge.excalidrawToMermaid(converted.elements)
        #expect(backToMermaid.contains("subgraph backend[\"Backend Tier\"]"))
        #expect(backToMermaid.contains("ui((\"Browser UI\"))"))
    }

    @Test("Mermaid and PlantUML sequence diagrams parse, lay out, and round-trip cleanly")
    func sequenceDiagramMermaidAndPlantUMLRoundTrip() throws {
        let mermaidSeq = """
        sequenceDiagram
          actor U as iPad User
          participant S as Mac Studio
          U->>S: PUT /api/projects/default/scenes/arch
          S-->>U: SSE event: studio
        """

        let res = try DiagramCodeBridge.mermaidToExcalidraw(mermaidSeq)
        guard case .sequence(let seq) = res.model else {
            Issue.record("Expected sequence model")
            return
        }
        #expect(seq.participants.count == 2)
        #expect(seq.participants[0].isActor)
        #expect(seq.messages.count == 2)
        #expect(!seq.messages[0].isDashed)
        #expect(seq.messages[1].isDashed)

        // Verify top/bottom participant boxes, lifelines, and message arrows exist
        #expect(res.elements.contains(where: { $0.id == "U-top" && $0.type == .rectangle }))
        #expect(res.elements.contains(where: { $0.id == "U-bottom" && $0.type == .rectangle }))
        #expect(res.elements.contains(where: { $0.id == "S-lifeline" && $0.type == .line }))
        #expect(res.elements.filter { $0.type == .arrow }.count == 2)

        // Extract back from elements -> sequence model
        let extractedMermaid = DiagramCodeBridge.excalidrawToMermaid(res.elements)
        #expect(extractedMermaid.hasPrefix("sequenceDiagram\n"))
        #expect(extractedMermaid.contains("U->>S: PUT /api/projects/default/scenes/arch"))
        #expect(extractedMermaid.contains("S-->>U: SSE event: studio"))

        // Also parse PlantUML sequence diagram directly
        let pumlSeq = """
        @startuml
        participant "Browser" as B
        participant "Server" as S
        B -> S : Request
        S --> B : Response
        @enduml
        """
        let pumlRes = try DiagramCodeBridge.plantUMLToExcalidraw(pumlSeq)
        guard case .sequence(let pSeq) = pumlRes.model else {
            Issue.record("Expected sequence model from PlantUML")
            return
        }
        #expect(pSeq.participants.map(\.id) == ["B", "S"])
        #expect(pSeq.messages.count == 2)
        #expect(!pSeq.messages[0].isDashed)
        #expect(pSeq.messages[1].isDashed)
    }

    @Test("Invalid Mermaid and PlantUML syntax throws descriptive DiagramBridgeError")
    func diagramBridgeInvalidSyntaxErrors() {
        #expect(throws: DiagramBridgeError.emptyInput(.mermaid)) {
            _ = try DiagramCodeBridge.parseMermaid("   \n  ")
        }

        do {
            _ = try DiagramCodeBridge.parseMermaid("pie title Pets\n  \"Dogs\" : 386")
            Issue.record("Expected unsupportedDiagram")
        } catch let err as DiagramBridgeError {
            guard case .unsupportedDiagram = err else {
                Issue.record("Unexpected error: \(err)")
                return
            }
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }

        do {
            _ = try DiagramCodeBridge.parseMermaid("flowchart LR\n  subgraph sg1\n    A --> B")
            Issue.record("Expected parseError for unclosed subgraph")
        } catch let err as DiagramBridgeError {
            guard case .parseError = err else {
                Issue.record("Unexpected error: \(err)")
                return
            }
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }

        do {
            _ = try DiagramCodeBridge.parseMermaid("flowchart TB\n  A[\"unclosed")
            Issue.record("Expected parseError for unclosed bracket")
        } catch let err as DiagramBridgeError {
            guard case .parseError = err else {
                Issue.record("Unexpected error: \(err)")
                return
            }
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }

        #expect(throws: DiagramBridgeError.emptyInput(.plantuml)) {
            _ = try DiagramCodeBridge.parsePlantUML("")
        }

        do {
            _ = try DiagramCodeBridge.parsePlantUML("@startuml\n}\n@enduml")
            Issue.record("Expected parseError for stray '}'")
        } catch let err as DiagramBridgeError {
            guard case .parseError = err else {
                Issue.record("Unexpected error: \(err)")
                return
            }
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }

        do {
            _ = try DiagramCodeBridge.parsePlantUML("@startuml\npackage \"P\" {\nrectangle A\n@enduml")
            Issue.record("Expected parseError for unclosed block")
        } catch let err as DiagramBridgeError {
            guard case .parseError = err else {
                Issue.record("Unexpected error: \(err)")
                return
            }
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }

        do {
            _ = try DiagramCodeBridge.parsePlantUML("@startuml\nthis is not valid plantuml syntax!!!\n@enduml")
            Issue.record("Expected parseError for unrecognized line")
        } catch let err as DiagramBridgeError {
            guard case .parseError = err else {
                Issue.record("Unexpected error: \(err)")
                return
            }
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("LocalFileWorkspaceStore saveScene skips rewriting immutable assets already on disk")
    func saveSceneSkipsRewritingImmutableAssetsAndPreservesInlineFallback() async throws {
        try await withTempDir { root in
            let store = LocalFileWorkspaceStore(rootURL: root, autoBootstrap: false)
            let proj = try await store.createProject(name: "Perf Workspace")
            let file = ExcalidrawBinaryFile(
                id: "asset_immutable_1",
                mimeType: "image/png",
                dataURL: "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=",
                created: 1700000000
            )
            let img = ExcalidrawElement(
                id: "img-node",
                type: .image,
                x: 20,
                y: 20,
                width: 100,
                height: 100,
                fileId: file.id
            )
            let initialDoc = ExcalidrawDocument(elements: [img], files: [file.id: file])
            let scene = try await store.createScene(project: proj.slug, name: "Board", document: initialDoc)

            let assetURL = store.assetFileURL(project: proj.slug, assetId: file.id)
            #expect(FileManager.default.fileExists(atPath: assetURL.path))

            // Backdate the asset file mtime by 120 seconds so any redundant rewrite would bump it.
            let sentinelDate = Date(timeIntervalSince1970: 1_700_000_000)
            try FileManager.default.setAttributes([.modificationDate: sentinelDate], ofItemAtPath: assetURL.path)

            var updatedDoc = initialDoc
            updatedDoc.elements.append(
                ExcalidrawElement.makeRectangle(id: "r1", x: 180, y: 40, width: 120, height: 60)
            )
            _ = try await store.saveScene(
                project: proj.slug,
                scene: scene.slug,
                document: updatedDoc,
                mermaid: nil,
                plantuml: nil
            )

            let attrsAfter = try FileManager.default.attributesOfItem(atPath: assetURL.path)
            let mtimeAfter = try #require(attrsAfter[.modificationDate] as? Date)
            #expect(abs(mtimeAfter.timeIntervalSince(sentinelDate)) < 0.001)

            let reloaded = try await store.getScene(project: proj.slug, scene: scene.slug)
            #expect(reloaded.elements.count == 2)
            #expect(reloaded.files[file.id]?.dataURL == file.dataURL)
        }
    }
}
