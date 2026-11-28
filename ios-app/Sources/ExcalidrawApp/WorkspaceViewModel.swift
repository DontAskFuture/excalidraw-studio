import Combine
import CoreGraphics
import ExcalidrawCore
import ExcalidrawRenderer
import ExcalidrawSync
import Foundation
import SwiftUI

// MARK: - Supporting Types

public enum WorkspaceMode: String, CaseIterable, Identifiable, Sendable {
    case local
    case remote

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .local: return "Local / iCloud Drive"
        case .remote: return "Remote Mac Server"
        }
    }
}

public enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
    case excalidraw
    case png
    case svg
    case mermaid
    case plantuml

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .excalidraw: return "Excalidraw Scene (.excalidraw)"
        case .png: return "PNG Image (.png)"
        case .svg: return "SVG Vector (.svg)"
        case .mermaid: return "Mermaid Diagram (.mmd)"
        case .plantuml: return "PlantUML Diagram (.puml)"
        }
    }

    public var fileExtension: String {
        switch self {
        case .excalidraw: return "excalidraw"
        case .png: return "png"
        case .svg: return "svg"
        case .mermaid: return "mmd"
        case .plantuml: return "puml"
        }
    }

    public var mimeType: String {
        switch self {
        case .excalidraw: return "application/json"
        case .png: return "image/png"
        case .svg: return "image/svg+xml"
        case .mermaid, .plantuml: return "text/plain"
        }
    }
}

public struct InlineTextEditSession: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var textElementID: String?
    public var containerElementID: String?
    public var scenePoint: CGPoint
    public var text: String
    public var fontSize: Double

    public init(
        id: UUID = UUID(),
        textElementID: String? = nil,
        containerElementID: String? = nil,
        scenePoint: CGPoint,
        text: String = "",
        fontSize: Double = 20.0
    ) {
        self.id = id
        self.textElementID = textElementID
        self.containerElementID = containerElementID
        self.scenePoint = scenePoint
        self.text = text
        self.fontSize = fontSize
    }
}

public struct ShareSheetItem: Identifiable, Sendable {
    public let id = UUID()
    public let url: URL

    public init(url: URL) {
        self.url = url
    }
}

public enum WorkspaceViewModelError: Error, LocalizedError, Sendable {
    case snapshotRenderFailed
    case noActiveScene

    public var errorDescription: String? {
        switch self {
        case .snapshotRenderFailed:
            return "Unable to render PNG snapshot for the current scene."
        case .noActiveScene:
            return "No active scene is currently open."
        }
    }
}

// MARK: - WorkspaceViewModel

/// Main app coordinator bridging `SceneStore`, `StudioWorkspaceClient` (Local/iCloud Drive &
/// Remote Mac Server), 400ms debounced atomic autosave, live SSE updates, two-way offline
/// Mermaid/PlantUML sync (`DiagramCodeBridge`), and PNG/SVG/JSON export.
@MainActor
public final class WorkspaceViewModel: ObservableObject {

    // MARK: Persistence Keys

    private enum DefaultsKey {
        static let workspaceMode = "excalidraw.studio.workspaceMode"
        static let remoteServerURL = "excalidraw.studio.remoteServerURL"
        static let applePencilOnly = "excalidraw.studio.applePencilOnly"
        static let gridMode = "excalidraw.studio.gridMode"
    }

    public nonisolated static let defaultRemoteURL = "http://127.0.0.1:3001"
    public nonisolated static let iCloudContainerID = "iCloud.com.excalidraw.studio"

    // MARK: Core Dependencies

    public let sceneStore: SceneStore
    private let userDefaults: UserDefaults
    private var client: any StudioWorkspaceClient
    private var remoteClient: RemoteStudioClient?

    // MARK: Published Workspace State

    @Published public var workspaceMode: WorkspaceMode
    @Published public var remoteServerURL: String
    @Published public var applePencilOnlyDrawing: Bool {
        didSet { userDefaults.set(applePencilOnlyDrawing, forKey: DefaultsKey.applePencilOnly) }
    }
    @Published public var gridMode: CanvasGridMode {
        didSet { userDefaults.set(Int(gridMode.rawValue), forKey: DefaultsKey.gridMode) }
    }

    @Published public private(set) var projects: [ProjectSummary] = []
    @Published public var selectedProjectSlug: String?
    @Published public var selectedSceneSlug: String?
    @Published public private(set) var storageStatus: StorageConfigStatus?

    @Published public private(set) var isLoading: Bool = false
    @Published public private(set) var isSaving: Bool = false
    @Published public private(set) var lastSavedAt: Date?
    @Published public private(set) var liveSyncState: LiveSyncConnectionState = .disconnected
    @Published public private(set) var liveSyncIndicatorText: String?
    @Published public var errorMessage: String?

    // Code Sync State (Mermaid / PlantUML)
    @Published public var activeCodeFormat: DiagramCodeFormat = .mermaid
    @Published public var mermaidCode: String = ""
    @Published public var plantUMLCode: String = ""
    @Published public var codeSyncError: String?
    @Published public var externalCodeChangeNotice: String?
    @Published public var liveCodeAutoSync: Bool = false

    // Inline Text Editor & Export State
    @Published public var inlineTextSession: InlineTextEditSession?
    @Published public var shareSheetItem: ShareSheetItem?
    @Published public var viewportSize: CGSize = CGSize(width: 1024, height: 768)

    // Tool Memory (for Apple Pencil double-tap eraser toggle)
    public private(set) var lastNonEraserTool: ToolType = .freedraw

    // MARK: Private Tasks & Subscriptions

    private var cancellables: Set<AnyCancellable> = []
    private var autosaveTask: Task<Void, Never>?
    private var liveEventsTask: Task<Void, Never>?
    private var connectionStateTask: Task<Void, Never>?
    private var liveToastTask: Task<Void, Never>?
    private var codeAutoSyncTask: Task<Void, Never>?
    private var isSuppressingAutosave: Bool = false
    private var hasBootstrapped: Bool = false

    private var hasInjectedClient: Bool = false

    private let autosaveDelayNanoseconds: UInt64 = 400_000_000 // 400ms debounced atomic autosave

    // MARK: Initialization

    public init(
        sceneStore: SceneStore? = nil,
        userDefaults: UserDefaults = .standard,
        initialClient: (any StudioWorkspaceClient)? = nil
    ) {
        self.sceneStore = sceneStore ?? SceneStore()
        self.userDefaults = userDefaults

        let savedModeRaw = userDefaults.string(forKey: DefaultsKey.workspaceMode) ?? WorkspaceMode.local.rawValue
        let savedMode = WorkspaceMode(rawValue: savedModeRaw) ?? .local
        let savedURL = userDefaults.string(forKey: DefaultsKey.remoteServerURL) ?? Self.defaultRemoteURL
        let savedPencilOnly = userDefaults.object(forKey: DefaultsKey.applePencilOnly) as? Bool ?? true
        let savedGridRaw = userDefaults.object(forKey: DefaultsKey.gridMode) as? Int ?? Int(CanvasGridMode.dots.rawValue)

        self.workspaceMode = savedMode
        self.remoteServerURL = savedURL
        self.applePencilOnlyDrawing = savedPencilOnly
        self.gridMode = CanvasGridMode(rawValue: UInt32(savedGridRaw)) ?? .dots

        if let initialClient {
            self.client = initialClient
            self.remoteClient = initialClient as? RemoteStudioClient
            self.hasInjectedClient = true
        } else if savedMode == .remote, let remote = try? RemoteStudioClient(serverURLString: savedURL) {
            self.client = remote
            self.remoteClient = remote
        } else {
            self.workspaceMode = .local
            // Resolve local Documents path synchronously (no main-thread iCloud IPC);
            // bootstrapIfNeeded() upgrades to the iCloud ubiquity container off-main-thread if enabled.
            let localURL = Self.localDocumentsWorkspaceURL()
            self.client = LocalFileWorkspaceStore(rootURL: localURL)
            self.remoteClient = nil
        }

        setupBindings()
    }

    private nonisolated static func localDocumentsWorkspaceURL() -> URL {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        return docs.appendingPathComponent("ExcalidrawStudio", isDirectory: true)
    }

    /// Resolves iCloud Drive ubiquity container off the main thread to avoid Main Thread Checker warnings.
    private nonisolated static func resolveBestLocalWorkspaceURL() async -> URL {
        await Task.detached(priority: .utility) {
            LocalFileWorkspaceStore.defaultWorkspaceURL(
                iCloudContainerIdentifier: WorkspaceViewModel.iCloudContainerID
            )
        }.value
    }

    deinit {
        autosaveTask?.cancel()
        liveEventsTask?.cancel()
        connectionStateTask?.cancel()
        liveToastTask?.cancel()
        codeAutoSyncTask?.cancel()
    }

    private func setupBindings() {
        sceneStore.$activeTool
            .sink { [weak self] tool in
                guard let self else { return }
                if tool != .eraser {
                    self.lastNonEraserTool = tool
                }
            }
            .store(in: &cancellables)

        sceneStore.$document
            .dropFirst()
            .sink { [weak self] _ in
                guard let self else { return }
                if !self.isSuppressingAutosave && self.sceneStore.isDirty {
                    self.scheduleDebouncedAutosave()
                }
            }
            .store(in: &cancellables)

        sceneStore.$isDirty
            .sink { [weak self] dirty in
                guard let self else { return }
                if dirty && !self.isSuppressingAutosave {
                    self.scheduleDebouncedAutosave()
                }
            }
            .store(in: &cancellables)
    }

    // MARK: Computed Metadata

    public var currentProject: ProjectSummary? {
        guard let slug = selectedProjectSlug else { return nil }
        return projects.first { $0.slug == slug }
    }

    public var currentSceneMeta: SceneMeta? {
        guard let sceneSlug = selectedSceneSlug else { return nil }
        return currentProject?.scenes.first { $0.slug == sceneSlug }
    }

    public var activeSceneTitle: String {
        currentSceneMeta?.name ?? "Untitled Scene"
    }

    // MARK: Bootstrap & Workspace Mode Switching

    public func bootstrapIfNeeded() async {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true
        if workspaceMode == .local && !hasInjectedClient {
            let bestLocalURL = await Self.resolveBestLocalWorkspaceURL()
            if let existing = client as? LocalFileWorkspaceStore, existing.rootURL != bestLocalURL.standardizedFileURL {
                client = LocalFileWorkspaceStore(rootURL: bestLocalURL)
            }
        }
        await reloadWorkspace(selectInitialScene: true)
        startLiveSubscriptions()
    }

    public func switchWorkspaceMode(to mode: WorkspaceMode, serverURL: String? = nil) async {
        await flushPendingAutosave()

        let normalizedURL = (serverURL ?? remoteServerURL).trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalizedURL.isEmpty {
            remoteServerURL = normalizedURL
            userDefaults.set(normalizedURL, forKey: DefaultsKey.remoteServerURL)
        }

        stopLiveSubscriptions()

        switch mode {
        case .local:
            let localURL = await Self.resolveBestLocalWorkspaceURL()
            client = LocalFileWorkspaceStore(rootURL: localURL)
            remoteClient = nil
            hasInjectedClient = false
            workspaceMode = .local
            liveSyncState = .connected
            userDefaults.set(WorkspaceMode.local.rawValue, forKey: DefaultsKey.workspaceMode)

        case .remote:
            do {
                let remote = try RemoteStudioClient(serverURLString: remoteServerURL)
                client = remote
                remoteClient = remote
                workspaceMode = .remote
                liveSyncState = .connecting
                userDefaults.set(WorkspaceMode.remote.rawValue, forKey: DefaultsKey.workspaceMode)
            } catch {
                errorMessage = error.localizedDescription
                return
            }
        }

        selectedProjectSlug = nil
        selectedSceneSlug = nil
        await reloadWorkspace(selectInitialScene: true)
        startLiveSubscriptions()
    }

    public func testRemoteConnection(urlString: String) async -> Result<StorageConfigStatus, Error> {
        do {
            let probe = try RemoteStudioClient(serverURLString: urlString)
            let status = try await probe.testConnection()
            return .success(status)
        } catch {
            return .failure(error)
        }
    }

    public func reloadWorkspace(selectInitialScene: Bool = false) async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let loadedProjects = try await client.listProjects()
            self.projects = loadedProjects
            self.storageStatus = try? await client.storageStatus()

            if selectInitialScene || selectedProjectSlug == nil || selectedSceneSlug == nil {
                if let firstProject = loadedProjects.first,
                   let firstScene = firstProject.scenes.first {
                    await openScene(project: firstProject.slug, scene: firstScene.slug)
                } else if let firstProject = loadedProjects.first {
                    selectedProjectSlug = firstProject.slug
                    selectedSceneSlug = nil
                    isSuppressingAutosave = true
                    sceneStore.loadDocument(.empty())
                    isSuppressingAutosave = false
                }
            } else if let proj = selectedProjectSlug, let scene = selectedSceneSlug {
                let stillExists = loadedProjects
                    .first(where: { $0.slug == proj })?
                    .scenes.contains(where: { $0.slug == scene }) ?? false
                if !stillExists,
                   let firstProject = loadedProjects.first,
                   let firstScene = firstProject.scenes.first {
                    await openScene(project: firstProject.slug, scene: firstScene.slug)
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: Project & Scene CRUD

    public func openScene(project: String, scene: String) async {
        if selectedProjectSlug != nil && selectedSceneSlug != nil &&
            (selectedProjectSlug != project || selectedSceneSlug != scene) {
            await flushPendingAutosave()
        }

        isLoading = true
        errorMessage = nil
        inlineTextSession = nil
        defer { isLoading = false }

        do {
            let doc = try await client.getScene(project: project, scene: scene)
            selectedProjectSlug = project
            selectedSceneSlug = scene

            isSuppressingAutosave = true
            sceneStore.loadDocument(doc, resetHistory: true, preserveViewport: false)
            isSuppressingAutosave = false

            if viewportSize.width > 0 && viewportSize.height > 0 &&
                doc.appState.scrollX == nil && doc.appState.scrollY == nil {
                sceneStore.fitToContent(viewportSize: viewportSize)
            }

            await loadCompanionCode(project: project, scene: scene)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func createProject(name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        errorMessage = nil

        do {
            let created = try await client.createProject(name: trimmed)
            let sceneMeta = try await client.createScene(project: created.slug, name: "Main Scene")
            await refreshProjectsList()
            await openScene(project: created.slug, scene: sceneMeta.slug)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func renameProject(slug: String, newName: String) async {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        errorMessage = nil

        do {
            let updated = try await client.renameProject(slug: slug, name: trimmed)
            if selectedProjectSlug == slug {
                selectedProjectSlug = updated.slug
            }
            await refreshProjectsList()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func deleteProject(slug: String) async {
        errorMessage = nil
        do {
            try await client.deleteProject(slug: slug)
            if selectedProjectSlug == slug {
                selectedProjectSlug = nil
                selectedSceneSlug = nil
            }
            await reloadWorkspace(selectInitialScene: selectedSceneSlug == nil)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func createScene(inProject projectSlug: String, name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        errorMessage = nil

        do {
            let created = try await client.createScene(
                project: projectSlug,
                name: trimmed,
                document: .empty()
            )
            await refreshProjectsList()
            await openScene(project: projectSlug, scene: created.slug)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func renameScene(project: String, scene: String, newName: String) async {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        errorMessage = nil

        do {
            let relocated = try await client.renameOrMoveScene(
                project: project,
                scene: scene,
                name: trimmed,
                targetProject: nil
            )
            if selectedProjectSlug == project && selectedSceneSlug == scene {
                selectedProjectSlug = relocated.project
                selectedSceneSlug = relocated.scene.slug
            }
            await refreshProjectsList()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func moveScene(fromProject: String, scene: String, toProject: String) async {
        guard fromProject != toProject else { return }
        errorMessage = nil

        if selectedProjectSlug == fromProject && selectedSceneSlug == scene {
            await flushPendingAutosave()
        }

        do {
            let relocated = try await client.renameOrMoveScene(
                project: fromProject,
                scene: scene,
                name: nil,
                targetProject: toProject
            )
            if selectedProjectSlug == fromProject && selectedSceneSlug == scene {
                selectedProjectSlug = relocated.project
                selectedSceneSlug = relocated.scene.slug
            }
            await refreshProjectsList()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func deleteScene(project: String, scene: String) async {
        errorMessage = nil
        do {
            try await client.deleteScene(project: project, scene: scene)
            let wasSelected = (selectedProjectSlug == project && selectedSceneSlug == scene)
            if wasSelected {
                selectedSceneSlug = nil
            }
            await reloadWorkspace(selectInitialScene: wasSelected)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func refreshProjectsList() async {
        if let updated = try? await client.listProjects() {
            projects = updated
        }
    }

    // MARK: Debounced Atomic Autosave (400ms)

    public func scheduleDebouncedAutosave() {
        guard selectedProjectSlug != nil, selectedSceneSlug != nil else { return }
        autosaveTask?.cancel()
        autosaveTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: self?.autosaveDelayNanoseconds ?? 400_000_000)
            } catch {
                return
            }
            await self?.performSaveNow()
        }
    }

    public func flushPendingAutosave() async {
        autosaveTask?.cancel()
        autosaveTask = nil
        if sceneStore.isDirty {
            await performSaveNow()
        }
    }

    public func performSaveNow() async {
        guard let project = selectedProjectSlug,
              let scene = selectedSceneSlug else {
            return
        }

        isSaving = true
        defer { isSaving = false }

        let snapshot = sceneStore.exportDocumentWithCurrentCamera()
        let mmd = mermaidCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : mermaidCode
        let puml = plantUMLCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : plantUMLCode

        do {
            _ = try await client.saveScene(
                project: project,
                scene: scene,
                document: snapshot,
                mermaid: mmd,
                plantuml: puml
            )
            sceneStore.markSaved()
            lastSavedAt = Date()
        } catch {
            errorMessage = "Save failed: \(error.localizedDescription)"
        }
    }

    // MARK: Live SSE Subscription & Remote Updates

    private func startLiveSubscriptions() {
        stopLiveSubscriptions()

        if let remoteClient {
            connectionStateTask = Task { [weak self] in
                for await state in remoteClient.connectionStateStream() {
                    guard !Task.isCancelled, let self else { break }
                    self.liveSyncState = state
                }
            }
        } else {
            liveSyncState = .connected
        }

        let stream = client.liveEvents()
        liveEventsTask = Task { [weak self] in
            for await event in stream {
                guard !Task.isCancelled, let self else { break }
                await self.handleLiveEvent(event)
            }
        }
    }

    private func stopLiveSubscriptions() {
        liveEventsTask?.cancel()
        liveEventsTask = nil
        connectionStateTask?.cancel()
        connectionStateTask = nil
    }

    private func handleLiveEvent(_ event: StudioLiveEvent) async {
        // Ignore self-emitted local storage events so local autosaves never cancel in-flight
        // edits, reload from disk over active strokes, or flash the remote "Live synced" badge.
        guard event.source != "local" else {
            return
        }

        // Refresh project sidebar for structural or scene changes (including rust-server's "projects_changed").
        switch event.kind {
        case "projects_changed",
             "project_created", "project_renamed", "project_deleted",
             "scene_created", "scene_deleted", "scene_moved", "scene_renamed":
            await refreshProjectsList()
            if let activeProject = selectedProjectSlug, let activeScene = selectedSceneSlug {
                let stillExists = projects
                    .first(where: { $0.slug == activeProject })?
                    .scenes.contains(where: { $0.slug == activeScene }) ?? false
                if !stillExists {
                    if let firstProject = projects.first, let firstScene = firstProject.scenes.first {
                        await openScene(project: firstProject.slug, scene: firstScene.slug)
                    } else {
                        selectedProjectSlug = projects.first?.slug
                        selectedSceneSlug = nil
                        isSuppressingAutosave = true
                        sceneStore.loadDocument(.empty())
                        isSuppressingAutosave = false
                    }
                    showLiveSyncedBadge("Live synced")
                    return
                }
            }
        default:
            break
        }

        guard let activeProject = selectedProjectSlug,
              let activeScene = selectedSceneSlug,
              event.project == activeProject,
              event.scene == activeScene else {
            return
        }

        if event.kind == "scene_code_updated" {
            await loadCompanionCode(project: activeProject, scene: activeScene)
            showLiveSyncedBadge("Live synced")
            return
        }

        if event.kind == "scene_updated" || event.kind == "scene_created" {
            do {
                let remoteDoc = try await client.getScene(project: activeProject, scene: activeScene)
                autosaveTask?.cancel()
                isSuppressingAutosave = true
                sceneStore.applyRemoteDocument(remoteDoc, preserveViewport: true)
                isSuppressingAutosave = false
                await loadCompanionCode(project: activeProject, scene: activeScene)
                showLiveSyncedBadge("Live synced")
            } catch {
                // Keep current canvas state intact if transient network fetch fails
            }
        }
    }

    private func showLiveSyncedBadge(_ text: String) {
        liveSyncIndicatorText = text
        liveToastTask?.cancel()
        liveToastTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 2_400_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.liveSyncIndicatorText = nil
        }
    }

    // MARK: Mermaid & PlantUML Two-Way Sync

    public func loadCompanionCode(project: String, scene: String) async {
        do {
            let codeDoc = try await client.getSceneCode(project: project, scene: scene)
            let elements = sceneStore.document.activeElements
            if let mmd = codeDoc.mermaid, !mmd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                mermaidCode = mmd
            } else {
                mermaidCode = DiagramCodeBridge.excalidrawToMermaid(elements)
            }
            if let puml = codeDoc.plantuml, !puml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                plantUMLCode = puml
            } else {
                plantUMLCode = DiagramCodeBridge.excalidrawToPlantUML(elements)
            }
            externalCodeChangeNotice = codeDoc.externalChange
            codeSyncError = nil
        } catch {
            refreshCodeFromCanvas()
        }
    }

    public func refreshCodeFromCanvas() {
        let elements = sceneStore.document.activeElements
        mermaidCode = DiagramCodeBridge.excalidrawToMermaid(elements)
        plantUMLCode = DiagramCodeBridge.excalidrawToPlantUML(elements)
        codeSyncError = nil
    }

    public func scheduleLiveCodeAutoSyncIfEnabled() {
        guard liveCodeAutoSync else { return }
        codeAutoSyncTask?.cancel()
        codeAutoSyncTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 550_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.applyCodeToCanvas(format: self?.activeCodeFormat ?? .mermaid, fitCamera: false)
        }
    }

    @discardableResult
    public func applyCodeToCanvas(format: DiagramCodeFormat, fitCamera: Bool = true) async -> Bool {
        let source = format == .mermaid ? mermaidCode : plantUMLCode
        do {
            let result = try DiagramCodeBridge.codeToExcalidraw(
                source,
                format: format,
                existingElements: sceneStore.document.activeElements
            )
            codeSyncError = nil

            // Replace canvas elements as a single undoable interactive edit.
            sceneStore.beginInteractiveEdit()
            let existingIDs = Set(sceneStore.document.activeElements.map(\.id))
            if !existingIDs.isEmpty {
                sceneStore.deleteElements(ids: existingIDs, recordHistory: false)
            }
            sceneStore.addElements(result.elements, select: false, recordHistory: false)
            sceneStore.endInteractiveEdit()

            // Synchronize the counterpart code format while keeping user's edited source intact.
            if format == .mermaid {
                plantUMLCode = result.plantuml
            } else {
                mermaidCode = result.mermaid
            }

            if fitCamera && viewportSize.width > 0 && viewportSize.height > 0 {
                sceneStore.fitToContent(viewportSize: viewportSize)
            }

            if let project = selectedProjectSlug, let scene = selectedSceneSlug {
                _ = try? await client.saveSceneCode(
                    project: project,
                    scene: scene,
                    mermaid: mermaidCode,
                    plantuml: plantUMLCode
                )
            }
            scheduleDebouncedAutosave()
            return true
        } catch {
            codeSyncError = error.localizedDescription
            return false
        }
    }

    // MARK: Inline Text Editing

    public func beginTextEdit(at scenePoint: CGPoint, targetElement: ExcalidrawElement? = nil) {
        if let target = targetElement {
            if target.type == .text {
                inlineTextSession = InlineTextEditSession(
                    textElementID: target.id,
                    containerElementID: target.containerId,
                    scenePoint: CGPoint(x: target.x, y: target.y),
                    text: target.text ?? "",
                    fontSize: target.fontSize ?? sceneStore.activeFontSize
                )
                return
            }

            // Check if the tapped container shape already has a bound text label.
            if let existingLabel = sceneStore.document.activeElements.first(where: {
                $0.type == .text && $0.containerId == target.id
            }) {
                let box = ElementGeometry.boundingBox(of: target)
                inlineTextSession = InlineTextEditSession(
                    textElementID: existingLabel.id,
                    containerElementID: target.id,
                    scenePoint: CGPoint(x: box.midX, y: box.midY),
                    text: existingLabel.text ?? "",
                    fontSize: existingLabel.fontSize ?? sceneStore.activeFontSize
                )
                return
            }

            // Otherwise start a new bound label centered inside the shape.
            if target.type == .rectangle || target.type == .diamond || target.type == .ellipse {
                let box = ElementGeometry.boundingBox(of: target)
                inlineTextSession = InlineTextEditSession(
                    textElementID: nil,
                    containerElementID: target.id,
                    scenePoint: CGPoint(x: box.midX, y: box.midY),
                    text: "",
                    fontSize: sceneStore.activeFontSize
                )
                return
            }
        }

        inlineTextSession = InlineTextEditSession(
            textElementID: nil,
            containerElementID: nil,
            scenePoint: scenePoint,
            text: "",
            fontSize: sceneStore.activeFontSize
        )
    }

    public func commitInlineTextEdit() {
        guard let session = inlineTextSession else { return }
        inlineTextSession = nil

        let trimmed = session.text.trimmingCharacters(in: .whitespacesAndNewlines)

        if let existingID = session.textElementID {
            if trimmed.isEmpty {
                sceneStore.deleteElements(ids: [existingID])
                return
            }
            let measured = ExcalidrawElement.estimateTextSize(text: session.text, fontSize: session.fontSize)
            sceneStore.mutateElement(id: existingID) { el in
                el.text = session.text
                el.originalText = session.text
                el.fontSize = session.fontSize
                el.width = Double(measured.width)
                el.height = Double(measured.height)
                if let cid = el.containerId,
                   let container = sceneStore.document.element(withID: cid),
                   !container.isDeleted {
                    let box = ElementGeometry.boundingBox(of: container)
                    el.x = Double(box.midX) - el.width * 0.5
                    el.y = Double(box.midY) - el.height * 0.5
                }
            }
            return
        }

        guard !trimmed.isEmpty else { return }

        if let containerID = session.containerElementID,
           let container = sceneStore.document.element(withID: containerID),
           !container.isDeleted {
            let box = ElementGeometry.boundingBox(of: container)
            let measured = ExcalidrawElement.estimateTextSize(text: session.text, fontSize: session.fontSize)
            let label = ExcalidrawElement.makeText(
                text: session.text,
                x: Double(box.midX) - Double(measured.width) * 0.5,
                y: Double(box.midY) - Double(measured.height) * 0.5,
                width: Double(measured.width),
                height: Double(measured.height),
                strokeColor: container.strokeColor,
                fontSize: session.fontSize,
                textAlign: TextAlign.center.rawValue,
                verticalAlign: VerticalAlign.middle.rawValue,
                containerId: containerID
            )
            sceneStore.beginInteractiveEdit()
            sceneStore.addElement(label, select: false, recordHistory: false)
            sceneStore.mutateElement(id: containerID, recordHistory: false) { el in
                var bound = el.boundElements ?? []
                bound.append(BoundElement(id: label.id, type: "text"))
                el.boundElements = bound
            }
            sceneStore.endInteractiveEdit()
        } else {
            let textEl = ExcalidrawElement.makeText(
                text: session.text,
                x: Double(session.scenePoint.x),
                y: Double(session.scenePoint.y),
                strokeColor: sceneStore.activeStrokeColor,
                fontSize: session.fontSize,
                opacity: sceneStore.activeOpacity
            )
            sceneStore.addElement(textEl, select: true)
        }
    }

    public func cancelInlineTextEdit() {
        inlineTextSession = nil
    }

    // MARK: Apple Pencil Double-Tap Eraser Toggle

    public func handlePencilDoubleTap() {
        if sceneStore.activeTool == .eraser {
            sceneStore.activeTool = lastNonEraserTool
        } else {
            lastNonEraserTool = sceneStore.activeTool
            sceneStore.activeTool = .eraser
        }
    }

    // MARK: Zoom Helpers

    public func zoomIn() {
        let center = CGPoint(x: viewportSize.width * 0.5, y: viewportSize.height * 0.5)
        sceneStore.camera.zoomAt(screenPoint: center, factor: 1.25)
    }

    public func zoomOut() {
        let center = CGPoint(x: viewportSize.width * 0.5, y: viewportSize.height * 0.5)
        sceneStore.camera.zoomAt(screenPoint: center, factor: 0.8)
    }

    public func resetZoom() {
        let center = CGPoint(x: viewportSize.width * 0.5, y: viewportSize.height * 0.5)
        sceneStore.camera.setZoom(1.0, around: center)
    }

    public func fitToContent() {
        sceneStore.fitToContent(viewportSize: viewportSize)
    }

    // MARK: Export (`.excalidraw`, PNG, SVG, `.mmd`, `.puml`)

    public func buildExportPayload(format: ExportFormat) throws -> ExportedFilePayload {
        let baseSlug = selectedSceneSlug ?? "excalidraw-scene"
        let filename = "\(baseSlug).\(format.fileExtension)"
        let snapshot = sceneStore.exportDocumentWithCurrentCamera()

        switch format {
        case .excalidraw:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(snapshot)
            return ExportedFilePayload(filename: filename, data: data, mimeType: format.mimeType)

        case .png:
            guard let pngData = CanvasSnapshotRenderer.renderPNG(document: snapshot, scale: 2.0, padding: 32.0) else {
                throw WorkspaceViewModelError.snapshotRenderFailed
            }
            return ExportedFilePayload(filename: filename, data: pngData, mimeType: format.mimeType)

        case .svg:
            let svg = CanvasSnapshotRenderer.renderSVG(document: snapshot, padding: 32.0)
            return ExportedFilePayload(filename: filename, data: Data(svg.utf8), mimeType: format.mimeType)

        case .mermaid:
            let text = mermaidCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? DiagramCodeBridge.excalidrawToMermaid(snapshot.activeElements)
                : mermaidCode
            return ExportedFilePayload(filename: filename, data: Data(text.utf8), mimeType: format.mimeType)

        case .plantuml:
            let text = plantUMLCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? DiagramCodeBridge.excalidrawToPlantUML(snapshot.activeElements)
                : plantUMLCode
            return ExportedFilePayload(filename: filename, data: Data(text.utf8), mimeType: format.mimeType)
        }
    }

    public func triggerExport(format: ExportFormat) {
        do {
            let payload = try buildExportPayload(format: format)
            let url = try payload.writeTemporaryFile()
            shareSheetItem = ShareSheetItem(url: url)
        } catch {
            errorMessage = "Export failed: \(error.localizedDescription)"
        }
    }
}
