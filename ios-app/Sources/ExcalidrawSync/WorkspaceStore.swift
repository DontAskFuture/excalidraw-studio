import Foundation
import ExcalidrawCore

// MARK: - Workspace Errors

/// Typed errors emitted by local and remote `StudioWorkspaceClient` implementations.
public enum WorkspaceError: Error, LocalizedError, Equatable, Sendable {
    case invalidSlug(label: String, value: String)
    case invalidAssetId(String)
    case badRequest(String)
    case notFound(String)
    case invalidURL(String)
    case httpError(statusCode: Int, message: String)
    case ioError(String)
    case encodingError(String)
    case decodingError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidSlug(let label, let value):
            return "Invalid \(label) slug '\(value)'"
        case .invalidAssetId(let value):
            return "Invalid asset ID '\(value)'"
        case .badRequest(let message):
            return message
        case .notFound(let message):
            return message
        case .invalidURL(let url):
            return "Invalid server URL: '\(url)'"
        case .httpError(let statusCode, let message):
            return "HTTP \(statusCode): \(message)"
        case .ioError(let message):
            return "File system error: \(message)"
        case .encodingError(let message):
            return "Failed to encode payload: \(message)"
        case .decodingError(let message):
            return "Failed to decode payload: \(message)"
        }
    }
}

// MARK: - Result Models (matching rust-server/src/models.rs)

/// Response returned when saving a scene (`PUT /api/projects/:project/scenes/:scene`).
public struct SaveSceneResult: Codable, Equatable, Hashable, Sendable {
    public var ok: Bool
    public var updatedAt: UInt64
    public var savedPath: String

    public init(ok: Bool = true, updatedAt: UInt64, savedPath: String = "") {
        self.ok = ok
        self.updatedAt = updatedAt
        self.savedPath = savedPath
    }

    enum CodingKeys: String, CodingKey {
        case ok
        case updatedAt = "updated_at"
        case savedPath = "saved_path"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? true
        self.updatedAt = try c.decodeIfPresent(UInt64.self, forKey: .updatedAt) ?? 0
        self.savedPath = try c.decodeIfPresent(String.self, forKey: .savedPath) ?? ""
    }
}

/// Response returned when saving companion `.mmd` / `.puml` code (`PUT .../code`).
public struct SaveSceneCodeResult: Codable, Equatable, Hashable, Sendable {
    public var ok: Bool
    public var mmdPath: String
    public var pumlPath: String

    public init(ok: Bool = true, mmdPath: String = "", pumlPath: String = "") {
        self.ok = ok
        self.mmdPath = mmdPath
        self.pumlPath = pumlPath
    }

    enum CodingKeys: String, CodingKey {
        case ok
        case mmdPath = "mmd_path"
        case pumlPath = "puml_path"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? true
        self.mmdPath = try c.decodeIfPresent(String.self, forKey: .mmdPath) ?? ""
        self.pumlPath = try c.decodeIfPresent(String.self, forKey: .pumlPath) ?? ""
    }
}

/// Response returned when renaming or moving a scene (`PATCH /api/projects/:project/scenes/:scene`).
public struct UpdatedSceneLocation: Codable, Equatable, Hashable, Sendable {
    public var project: String
    public var scene: SceneMeta

    public init(project: String, scene: SceneMeta) {
        self.project = project
        self.scene = scene
    }
}

/// Connection state for live event streams (used by Settings UI / connection badge).
public enum LiveSyncConnectionState: String, Equatable, Hashable, Sendable {
    case disconnected
    case connecting
    case connected
    case reconnecting
}

// MARK: - StudioWorkspaceClient Protocol

/// Unified asynchronous interface for both Local/iCloud on-device storage
/// (`LocalFileWorkspaceStore`) and Remote Mac Studio Server (`RemoteStudioClient`).
public protocol StudioWorkspaceClient: Sendable {
    /// Lists all projects and their scene metadata.
    func listProjects() async throws -> [ProjectSummary]

    /// Creates a new project with the given display name.
    func createProject(name: String) async throws -> ProjectSummary

    /// Renames an existing project by slug.
    func renameProject(slug: String, name: String) async throws -> ProjectSummary

    /// Permanently deletes a project and all its scenes/assets.
    func deleteProject(slug: String) async throws

    /// Creates a new scene in `project`, optionally seeded with an `ExcalidrawDocument`
    /// and/or companion Mermaid / PlantUML code.
    func createScene(
        project: String,
        name: String,
        document: ExcalidrawDocument?,
        mermaid: String?,
        plantuml: String?
    ) async throws -> SceneMeta

    /// Loads and asset-hydrates an Excalidraw scene document.
    func getScene(project: String, scene: String) async throws -> ExcalidrawDocument

    /// Persists an Excalidraw scene document and optional companion Mermaid/PlantUML code.
    func saveScene(
        project: String,
        scene: String,
        document: ExcalidrawDocument,
        mermaid: String?,
        plantuml: String?
    ) async throws -> SaveSceneResult

    /// Saves or updates a binary image asset for a project.
    func saveAsset(
        project: String,
        assetId: String,
        file: ExcalidrawBinaryFile
    ) async throws

    /// Loads companion `.mmd` / `.puml` code and external-change detection metadata.
    func getSceneCode(project: String, scene: String) async throws -> SceneCodeDocument

    /// Saves companion `.mmd` and/or `.puml` code files independently of the scene JSON.
    func saveSceneCode(
        project: String,
        scene: String,
        mermaid: String?,
        plantuml: String?
    ) async throws -> SaveSceneCodeResult

    /// Renames a scene and/or moves it (along with referenced assets & code files) to another project.
    func renameOrMoveScene(
        project: String,
        scene: String,
        name: String?,
        targetProject: String?
    ) async throws -> UpdatedSceneLocation

    /// Permanently deletes a scene and its companion `.mmd` / `.puml` files.
    func deleteScene(project: String, scene: String) async throws

    /// Returns storage directory configuration / diagnostics.
    func storageStatus() async throws -> StorageConfigStatus

    /// Subscribes to live workspace mutation events (SSE in remote mode, local event bus in local mode).
    func liveEvents() -> AsyncStream<StudioLiveEvent>
}

// MARK: - Convenience Default-Parameter Overloads

public extension StudioWorkspaceClient {
    func createScene(
        project: String,
        name: String,
        document: ExcalidrawDocument? = nil,
        mermaid: String? = nil,
        plantuml: String? = nil
    ) async throws -> SceneMeta {
        try await createScene(
            project: project,
            name: name,
            document: document,
            mermaid: mermaid,
            plantuml: plantuml
        )
    }

    func saveScene(
        project: String,
        scene: String,
        document: ExcalidrawDocument,
        mermaid: String? = nil,
        plantuml: String? = nil
    ) async throws -> SaveSceneResult {
        try await saveScene(
            project: project,
            scene: scene,
            document: document,
            mermaid: mermaid,
            plantuml: plantuml
        )
    }

    func saveSceneCode(
        project: String,
        scene: String,
        mermaid: String? = nil,
        plantuml: String? = nil
    ) async throws -> SaveSceneCodeResult {
        try await saveSceneCode(
            project: project,
            scene: scene,
            mermaid: mermaid,
            plantuml: plantuml
        )
    }

    func renameOrMoveScene(
        project: String,
        scene: String,
        name: String? = nil,
        targetProject: String? = nil
    ) async throws -> UpdatedSceneLocation {
        try await renameOrMoveScene(
            project: project,
            scene: scene,
            name: name,
            targetProject: targetProject
        )
    }
}

// MARK: - Internal Thread-Safe Broadcast Hub

/// Lock-protected multi-subscriber broadcaster for `AsyncStream<Value>`.
internal final class EventBroadcaster<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<Value>.Continuation] = [:]

    internal init() {}

    internal func subscribe() -> AsyncStream<Value> {
        let id = UUID()
        return AsyncStream { continuation in
            lock.lock()
            continuations[id] = continuation
            lock.unlock()

            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self.continuations.removeValue(forKey: id)
                self.lock.unlock()
            }
        }
    }

    internal func broadcast(_ value: Value) {
        lock.lock()
        let active = Array(continuations.values)
        lock.unlock()
        for continuation in active {
            continuation.yield(value)
        }
    }

    internal func finishAll() {
        lock.lock()
        let active = Array(continuations.values)
        continuations.removeAll()
        lock.unlock()
        for continuation in active {
            continuation.finish()
        }
    }
}
