import Foundation
import ExcalidrawCore

// MARK: - Incremental SSE Parser

/// A single parsed Server-Sent Events (SSE) frame per the WHATWG EventSource spec.
public struct SSEFrame: Equatable, Hashable, Sendable {
    public var event: String?
    public var data: String
    public var id: String?
    public var retry: Int?

    public init(event: String? = nil, data: String, id: String? = nil, retry: Int? = nil) {
        self.event = event
        self.data = data
        self.id = id
        self.retry = retry
    }
}

/// Pure, streaming Server-Sent Events parser handling arbitrary byte chunking,
/// `\r\n` / `\n` / `\r` line endings, keepalive comments (`: ping`), multi-line `data:`,
/// and decoding `event: studio` payloads into `StudioLiveEvent`.
public struct SSEParser: Sendable {
    private var lineBuffer: [UInt8] = []
    private var previousWasCR: Bool = false

    private var currentEvent: String?
    private var currentDataLines: [String] = []
    private var currentId: String?
    private var currentRetry: Int?

    public init() {}

    /// Feeds raw UTF-8 bytes from a streaming network response and returns any complete frames.
    public mutating func feed(_ data: Data) -> [SSEFrame] {
        var frames: [SSEFrame] = []
        for byte in data {
            if byte == 0x0A { // '\n'
                if previousWasCR {
                    previousWasCR = false
                    continue
                }
                if let frame = flushCurrentLine() {
                    frames.append(frame)
                }
            } else if byte == 0x0D { // '\r'
                if let frame = flushCurrentLine() {
                    frames.append(frame)
                }
                previousWasCR = true
            } else {
                previousWasCR = false
                lineBuffer.append(byte)
            }
        }
        return frames
    }

    /// Feeds a string chunk and returns any complete frames.
    public mutating func feed(_ chunk: String) -> [SSEFrame] {
        feed(Data(chunk.utf8))
    }

    /// Resets any partially buffered frame (e.g. upon SSE reconnect).
    public mutating func reset() {
        lineBuffer.removeAll(keepingCapacity: true)
        previousWasCR = false
        currentEvent = nil
        currentDataLines.removeAll(keepingCapacity: true)
        currentId = nil
        currentRetry = nil
    }

    private mutating func flushCurrentLine() -> SSEFrame? {
        let line = String(decoding: lineBuffer, as: UTF8.self)
        lineBuffer.removeAll(keepingCapacity: true)

        // Blank line dispatches the accumulated event
        if line.isEmpty {
            defer {
                currentEvent = nil
                currentDataLines.removeAll(keepingCapacity: true)
                currentRetry = nil
            }
            guard !currentDataLines.isEmpty else {
                return nil
            }
            return SSEFrame(
                event: currentEvent,
                data: currentDataLines.joined(separator: "\n"),
                id: currentId,
                retry: currentRetry
            )
        }

        // Comment line (e.g. `: ping` keepalive) — ignore
        if line.hasPrefix(":") {
            return nil
        }

        let field: String
        var value: String
        if let colonIndex = line.firstIndex(of: ":") {
            field = String(line[..<colonIndex])
            var valueStart = line.index(after: colonIndex)
            if valueStart < line.endIndex && line[valueStart] == " " {
                valueStart = line.index(after: valueStart)
            }
            value = String(line[valueStart...])
        } else {
            field = line
            value = ""
        }

        switch field {
        case "event":
            currentEvent = value
        case "data":
            currentDataLines.append(value)
        case "id":
            if !value.contains("\0") {
                currentId = value
            }
        case "retry":
            if let ms = Int(value), ms >= 0 {
                currentRetry = ms
            }
        default:
            break
        }
        return nil
    }

    /// Decodes a parsed SSE frame into a `StudioLiveEvent` when `event` is `"studio"` (or omitted),
    /// optionally filtering out echoes whose `clientId == ignoringClientId`.
    public static func decodeStudioEvent(
        from frame: SSEFrame,
        ignoringClientId: String? = nil
    ) -> StudioLiveEvent? {
        if let eventName = frame.event, !eventName.isEmpty, eventName != "studio" {
            return nil
        }
        guard let data = frame.data.data(using: .utf8) else {
            return nil
        }
        guard let event = try? JSONDecoder().decode(StudioLiveEvent.self, from: data) else {
            return nil
        }
        if let ignoringClientId,
           !ignoringClientId.isEmpty,
           event.clientId == ignoringClientId {
            return nil
        }
        return event
    }
}

// MARK: - Remote Request / Response Wire DTOs (matching rust-server/src/models.rs)

private struct ProjectsListWireResponse: Decodable {
    let dataDir: String
    let defaultDataDir: String
    let isCustomDataDir: Bool
    let projects: [ProjectSummary]

    enum CodingKeys: String, CodingKey {
        case dataDir = "data_dir"
        case defaultDataDir = "default_data_dir"
        case isCustomDataDir = "is_custom_data_dir"
        case projects
    }
}

private struct CreateProjectWireRequest: Encodable {
    let name: String
}

private struct RenameProjectWireRequest: Encodable {
    let name: String
}

private struct CreateSceneWireRequest: Encodable {
    let name: String
    let elements: [ExcalidrawElement]
    let appState: ExcalidrawAppState
    let files: [String: ExcalidrawBinaryFile]
    let mermaid: String?
    let plantuml: String?
}

private struct SaveSceneWireRequest: Encodable {
    let elements: [ExcalidrawElement]
    let appState: ExcalidrawAppState
    let assetIds: [String]
    let mermaid: String?
    let plantuml: String?

    enum CodingKeys: String, CodingKey {
        case elements
        case appState
        case assetIds = "asset_ids"
        case mermaid
        case plantuml
    }
}

private struct SaveSceneCodeWireRequest: Encodable {
    let mermaid: String?
    let plantuml: String?
}

private struct UpdateSceneMetaWireRequest: Encodable {
    let name: String?
    let targetProject: String?

    enum CodingKeys: String, CodingKey {
        case name
        case targetProject = "target_project"
    }
}

private struct ServerErrorWireResponse: Decodable {
    let error: String?
}

// MARK: - RemoteStudioClient

/// `URLSession`-based HTTP + SSE client connecting to a running Mac `excalidraw-rust-server`
/// over LAN (`http://<host>:3001`) or Tailscale.
///
/// - Sends a stable `X-Studio-Client-Id` header on every HTTP request so own-client
///   SSE echoes are filtered out cleanly.
/// - Streams real-time mutations from `GET /api/events` via `URLSession.bytes(for:)` with
///   automatic exponential backoff reconnect.
public final class RemoteStudioClient: StudioWorkspaceClient, @unchecked Sendable {
    public let baseURL: URL
    public let clientId: String

    private let restSession: URLSession
    private let sseSession: URLSession
    private let initialReconnectDelay: TimeInterval
    private let maxReconnectDelay: TimeInterval

    private let lock = NSLock()
    private var uploadedAssetKeys = Set<String>()
    private var _connectionState: LiveSyncConnectionState = .disconnected
    private let stateBroadcaster = EventBroadcaster<LiveSyncConnectionState>()

    /// Current live SSE connection state.
    public var connectionState: LiveSyncConnectionState {
        lock.lock()
        defer { lock.unlock() }
        return _connectionState
    }

    /// Stream of SSE connection state transitions (`.connecting`, `.connected`, `.reconnecting`, `.disconnected`).
    public func connectionStateStream() -> AsyncStream<LiveSyncConnectionState> {
        let initial = connectionState
        let upstream = stateBroadcaster.subscribe()
        return AsyncStream { continuation in
            continuation.yield(initial)
            let task = Task {
                for await state in upstream {
                    continuation.yield(state)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public init(
        baseURL: URL,
        clientId: String = RemoteStudioClient.makeClientId(),
        session: URLSession? = nil,
        initialReconnectDelay: TimeInterval = 0.5,
        maxReconnectDelay: TimeInterval = 30.0
    ) {
        self.baseURL = Self.normalizeBaseURL(baseURL)
        self.clientId = clientId
        self.initialReconnectDelay = max(0.01, initialReconnectDelay)
        self.maxReconnectDelay = max(self.initialReconnectDelay, maxReconnectDelay)

        if let session {
            self.restSession = session
            self.sseSession = session
        } else {
            self.restSession = URLSession.shared
            let sseConfig = URLSessionConfiguration.default
            sseConfig.timeoutIntervalForRequest = 300
            sseConfig.timeoutIntervalForResource = .greatestFiniteMagnitude
            sseConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.sseSession = URLSession(configuration: sseConfig)
        }
    }

    public convenience init(
        serverURLString: String,
        clientId: String = RemoteStudioClient.makeClientId(),
        session: URLSession? = nil
    ) throws {
        let trimmed = serverURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            throw WorkspaceError.invalidURL(serverURLString)
        }
        self.init(baseURL: url, clientId: clientId, session: session)
    }

    public static func makeClientId() -> String {
        "ios-\(UUID().uuidString.lowercased())"
    }

    private static func normalizeBaseURL(_ url: URL) -> URL {
        var str = url.absoluteString
        while str.hasSuffix("/") {
            str.removeLast()
        }
        return URL(string: str) ?? url
    }

    private func isAssetPendingUpload(_ cacheKey: String) -> Bool {
        lock.withLock { !uploadedAssetKeys.contains(cacheKey) }
    }

    private func markAssetUploaded(_ cacheKey: String) {
        lock.withLock { _ = uploadedAssetKeys.insert(cacheKey) }
    }

    private func setConnectionState(_ next: LiveSyncConnectionState) {
        lock.lock()
        let changed = _connectionState != next
        _connectionState = next
        lock.unlock()
        if changed {
            stateBroadcaster.broadcast(next)
        }
    }

    // MARK: - StudioWorkspaceClient

    public func listProjects() async throws -> [ProjectSummary] {
        let resp: ProjectsListWireResponse = try await requestJSON(
            method: "GET",
            pathSegments: ["api", "projects"]
        )
        return resp.projects
    }

    public func createProject(name: String) async throws -> ProjectSummary {
        try await requestJSON(
            method: "POST",
            pathSegments: ["api", "projects"],
            body: CreateProjectWireRequest(name: name)
        )
    }

    public func renameProject(slug: String, name: String) async throws -> ProjectSummary {
        try await requestJSON(
            method: "PATCH",
            pathSegments: ["api", "projects", slug],
            body: RenameProjectWireRequest(name: name)
        )
    }

    public func deleteProject(slug: String) async throws {
        try await requestNoContent(
            method: "DELETE",
            pathSegments: ["api", "projects", slug]
        )
    }

    public func createScene(
        project: String,
        name: String,
        document: ExcalidrawDocument?,
        mermaid: String?,
        plantuml: String?
    ) async throws -> SceneMeta {
        let req = CreateSceneWireRequest(
            name: name,
            elements: document?.elements ?? [],
            appState: document?.appState ?? ExcalidrawAppState(),
            files: document?.files ?? [:],
            mermaid: mermaid,
            plantuml: plantuml
        )
        return try await requestJSON(
            method: "POST",
            pathSegments: ["api", "projects", project, "scenes"],
            body: req
        )
    }

    public func getScene(project: String, scene: String) async throws -> ExcalidrawDocument {
        try await requestJSON(
            method: "GET",
            pathSegments: ["api", "projects", project, "scenes", scene]
        )
    }

    public func saveScene(
        project: String,
        scene: String,
        document: ExcalidrawDocument,
        mermaid: String?,
        plantuml: String?
    ) async throws -> SaveSceneResult {
        // Upload any newly embedded binary files to `/api/projects/:project/assets/:id`
        // before saving scene JSON (matching studio-ui + rust-server asset flow).
        for (assetId, fileData) in document.files {
            let cacheKey = "\(project)/\(assetId)"
            let needsUpload = isAssetPendingUpload(cacheKey)
            if needsUpload {
                try await saveAsset(project: project, assetId: assetId, file: fileData)
                markAssetUploaded(cacheKey)
            }
        }

        var assetIds = Set(document.files.keys)
        for el in document.elements where !el.isDeleted {
            if let fid = el.fileId, !fid.isEmpty {
                assetIds.insert(fid)
            }
        }

        let payload = SaveSceneWireRequest(
            elements: document.elements,
            appState: document.appState,
            assetIds: Array(assetIds).sorted(),
            mermaid: mermaid,
            plantuml: plantuml
        )
        return try await requestJSON(
            method: "PUT",
            pathSegments: ["api", "projects", project, "scenes", scene],
            body: payload
        )
    }

    public func saveAsset(
        project: String,
        assetId: String,
        file: ExcalidrawBinaryFile
    ) async throws {
        struct OkWire: Decodable { let ok: Bool }
        let _: OkWire = try await requestJSON(
            method: "PUT",
            pathSegments: ["api", "projects", project, "assets", assetId],
            body: file
        )
    }

    public func getSceneCode(project: String, scene: String) async throws -> SceneCodeDocument {
        try await requestJSON(
            method: "GET",
            pathSegments: ["api", "projects", project, "scenes", scene, "code"]
        )
    }

    public func saveSceneCode(
        project: String,
        scene: String,
        mermaid: String?,
        plantuml: String?
    ) async throws -> SaveSceneCodeResult {
        try await requestJSON(
            method: "PUT",
            pathSegments: ["api", "projects", project, "scenes", scene, "code"],
            body: SaveSceneCodeWireRequest(mermaid: mermaid, plantuml: plantuml)
        )
    }

    public func renameOrMoveScene(
        project: String,
        scene: String,
        name: String?,
        targetProject: String?
    ) async throws -> UpdatedSceneLocation {
        try await requestJSON(
            method: "PATCH",
            pathSegments: ["api", "projects", project, "scenes", scene],
            body: UpdateSceneMetaWireRequest(name: name, targetProject: targetProject)
        )
    }

    public func deleteScene(project: String, scene: String) async throws {
        try await requestNoContent(
            method: "DELETE",
            pathSegments: ["api", "projects", project, "scenes", scene]
        )
    }

    public func storageStatus() async throws -> StorageConfigStatus {
        try await requestJSON(
            method: "GET",
            pathSegments: ["api", "storage", "config"]
        )
    }

    /// Fetches server-rendered SVG preview (`GET /api/projects/:project/scenes/:scene/preview.svg`).
    public func getScenePreviewSVG(project: String, scene: String) async throws -> String {
        let (data, _) = try await performRequest(
            method: "GET",
            pathSegments: ["api", "projects", project, "scenes", scene, "preview.svg"],
            bodyData: nil
        )
        return String(decoding: data, as: UTF8.self)
    }

    /// Verifies server connectivity and returns the remote server's storage configuration status.
    public func testConnection() async throws -> StorageConfigStatus {
        try await storageStatus()
    }

    // MARK: - Live SSE Consumer

    public func liveEvents() -> AsyncStream<StudioLiveEvent> {
        let eventsURL = buildURL(pathSegments: ["api", "events"])
        let clientId = self.clientId
        let sseSession = self.sseSession
        let initialDelay = self.initialReconnectDelay
        let maxDelay = self.maxReconnectDelay

        return AsyncStream { continuation in
            let streamTask = Task { [weak self] in
                var backoff = initialDelay
                var parser = SSEParser()
                var hasConnectedOnce = false

                while !Task.isCancelled {
                    self?.setConnectionState(hasConnectedOnce ? .reconnecting : .connecting)

                    var request = URLRequest(url: eventsURL)
                    request.httpMethod = "GET"
                    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
                    request.setValue(clientId, forHTTPHeaderField: "X-Studio-Client-Id")

                    do {
                        let (bytes, response) = try await sseSession.bytes(for: request)
                        guard let http = response as? HTTPURLResponse,
                              (200..<300).contains(http.statusCode) else {
                            throw WorkspaceError.httpError(
                                statusCode: (response as? HTTPURLResponse)?.statusCode ?? -1,
                                message: "SSE endpoint returned non-2xx status"
                            )
                        }

                        hasConnectedOnce = true
                        backoff = initialDelay
                        parser.reset()
                        self?.setConnectionState(.connected)

                        // Buffer raw bytes (NOT `bytes.lines`, which strips empty SSE delimiter lines!)
                        var chunk = Data()
                        chunk.reserveCapacity(1024)
                        var iterator = bytes.makeAsyncIterator()
                        while !Task.isCancelled, let byte = try await iterator.next() {
                            chunk.append(byte)
                            // Flush immediately on newline or buffer limit so events arrive with zero latency.
                            if byte == 0x0A || byte == 0x0D || chunk.count >= 512 {
                                let frames = parser.feed(chunk)
                                chunk.removeAll(keepingCapacity: true)
                                for frame in frames {
                                    if let liveEvent = SSEParser.decodeStudioEvent(
                                        from: frame,
                                        ignoringClientId: clientId
                                    ) {
                                        continuation.yield(liveEvent)
                                    }
                                }
                            }
                        }

                        if !chunk.isEmpty {
                            let frames = parser.feed(chunk)
                            for frame in frames {
                                if let liveEvent = SSEParser.decodeStudioEvent(
                                    from: frame,
                                    ignoringClientId: clientId
                                ) {
                                    continuation.yield(liveEvent)
                                }
                            }
                        }
                    } catch {
                        if Task.isCancelled {
                            break
                        }
                    }

                    if Task.isCancelled {
                        break
                    }

                    self?.setConnectionState(.reconnecting)
                    let sleepNanos = UInt64(backoff * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: sleepNanos)
                    backoff = min(backoff * 2.0, maxDelay)
                }

                self?.setConnectionState(.disconnected)
                continuation.finish()
            }

            continuation.onTermination = { [weak self] _ in
                streamTask.cancel()
                self?.setConnectionState(.disconnected)
            }
        }
    }

    // MARK: - HTTP Request Helpers

    private func buildURL(pathSegments: [String]) -> URL {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        let encoded = pathSegments.map {
            $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0
        }
        let pathString = "/" + encoded.joined(separator: "/")
        return URL(string: baseURL.absoluteString + pathString) ?? baseURL
    }

    private func requestJSON<Response: Decodable>(
        method: String,
        pathSegments: [String]
    ) async throws -> Response {
        let (data, _) = try await performRequest(method: method, pathSegments: pathSegments, bodyData: nil)
        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw WorkspaceError.decodingError(error.localizedDescription)
        }
    }

    private func requestJSON<Body: Encodable, Response: Decodable>(
        method: String,
        pathSegments: [String],
        body: Body
    ) async throws -> Response {
        let encoded: Data
        do {
            encoded = try JSONEncoder().encode(body)
        } catch {
            throw WorkspaceError.encodingError(error.localizedDescription)
        }
        let (data, _) = try await performRequest(method: method, pathSegments: pathSegments, bodyData: encoded)
        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw WorkspaceError.decodingError(error.localizedDescription)
        }
    }

    private func requestNoContent(
        method: String,
        pathSegments: [String]
    ) async throws {
        _ = try await performRequest(method: method, pathSegments: pathSegments, bodyData: nil)
    }

    private func performRequest(
        method: String,
        pathSegments: [String],
        bodyData: Data?
    ) async throws -> (Data, HTTPURLResponse) {
        let url = buildURL(pathSegments: pathSegments)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(clientId, forHTTPHeaderField: "X-Studio-Client-Id")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bodyData {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = bodyData
        }

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await restSession.data(for: request)
        } catch {
            throw WorkspaceError.ioError(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw WorkspaceError.httpError(statusCode: -1, message: "Invalid HTTP response")
        }

        guard (200..<300).contains(http.statusCode) else {
            let serverMsg = (try? JSONDecoder().decode(ServerErrorWireResponse.self, from: data))?.error
            let fallback = HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            let msg = serverMsg ?? fallback
            switch http.statusCode {
            case 400:
                throw WorkspaceError.badRequest(msg)
            case 404:
                throw WorkspaceError.notFound(msg)
            default:
                throw WorkspaceError.httpError(statusCode: http.statusCode, message: msg)
            }
        }

        return (data, http)
    }
}
