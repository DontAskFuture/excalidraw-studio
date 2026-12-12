import Combine
import CoreGraphics
import ExcalidrawAI
import ExcalidrawCore
import ExcalidrawRenderer
import ExcalidrawSync
import Foundation
import SwiftUI

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Supporting Types

public enum StudioAppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    public var symbolName: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max.fill"
        case .dark: return "moon.fill"
        }
    }

    public var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

public enum AutosaveInterval: Int, CaseIterable, Identifiable, Sendable {
    case off = 0
    case twoSeconds = 2
    case fiveSeconds = 5
    case tenSeconds = 10
    case thirtySeconds = 30

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .off: return "Manual (⌘S only)"
        case .twoSeconds: return "Every 2s"
        case .fiveSeconds: return "Every 5s (Default)"
        case .tenSeconds: return "Every 10s"
        case .thirtySeconds: return "Every 30s"
        }
    }

    public var isEnabled: Bool {
        self != .off
    }

    public var shortLabel: String {
        switch self {
        case .off: return "Off"
        case .twoSeconds: return "2s"
        case .fiveSeconds: return "5s"
        case .tenSeconds: return "10s"
        case .thirtySeconds: return "30s"
        }
    }

    public var nanoseconds: UInt64? {
        guard rawValue > 0 else { return nil }
        return UInt64(rawValue) * 1_000_000_000
    }
}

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
    public var containerBounds: CGRect?
    public var containerType: ElementType?
    public var containerAngle: Double
    public var scenePoint: CGPoint
    public var text: String
    public var fontSize: Double
    public var fontFamily: Int
    public var textColorHex: String
    public var textAlign: TextAlign

    public init(
        id: UUID = UUID(),
        textElementID: String? = nil,
        containerElementID: String? = nil,
        containerBounds: CGRect? = nil,
        containerType: ElementType? = nil,
        containerAngle: Double = 0,
        scenePoint: CGPoint,
        text: String = "",
        fontSize: Double = 20.0,
        fontFamily: Int = 5,
        textColorHex: String = "#1e1e1e",
        textAlign: TextAlign = .left
    ) {
        self.id = id
        self.textElementID = textElementID
        self.containerElementID = containerElementID
        self.containerBounds = containerBounds
        self.containerType = containerType
        self.containerAngle = containerAngle
        self.scenePoint = scenePoint
        self.text = text
        self.fontSize = fontSize
        self.fontFamily = fontFamily
        self.textColorHex = textColorHex
        self.textAlign = textAlign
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
        static let autosaveInterval = "excalidraw.studio.autosaveInterval"
        static let appearanceMode = "excalidraw.studio.appearanceMode"
        static let defaultCanvasBackgroundHex = "excalidraw.studio.defaultCanvasBackgroundHex"
    }

    public nonisolated static let defaultRemoteURL = "http://127.0.0.1:3001"
    public nonisolated static let iCloudContainerID = "iCloud.com.excalidraw.studio"

    // MARK: Core Dependencies

    public let sceneStore: SceneStore
    public let aiChat: AIChatViewModel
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
    @Published public var appearanceMode: StudioAppearanceMode {
        didSet {
            userDefaults.set(appearanceMode.rawValue, forKey: DefaultsKey.appearanceMode)
            if appearanceMode == .dark {
                effectiveDarkMode = true
            } else if appearanceMode == .light {
                effectiveDarkMode = false
            }
        }
    }
    /// Default canonical light-mode background hex used when creating new scenes (default `#ffffff`).
    @Published public var defaultCanvasBackgroundHex: String {
        didSet { userDefaults.set(defaultCanvasBackgroundHex, forKey: DefaultsKey.defaultCanvasBackgroundHex) }
    }
    /// Resolved dark mode flag taking `appearanceMode` + OS system color scheme into account.
    @Published public var effectiveDarkMode: Bool = false
    @Published public var autosaveInterval: AutosaveInterval {
        didSet {
            userDefaults.set(autosaveInterval.rawValue, forKey: DefaultsKey.autosaveInterval)
            rescheduleAutosaveForIntervalChange()
        }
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

    // Clipboard Paste Stagger Tracking
    private var lastClipboardSignature: String?
    private var lastCopiedSceneKey: String?
    private var consecutivePasteCount: Int = 0

    // MARK: Private Tasks & Subscriptions

    private var cancellables: Set<AnyCancellable> = []
    private var autosaveTask: Task<Void, Never>?
    private var inFlightSaveTask: Task<Void, Never>?
    private var liveEventsTask: Task<Void, Never>?
    private var connectionStateTask: Task<Void, Never>?
    private var liveToastTask: Task<Void, Never>?
    private var codeAutoSyncTask: Task<Void, Never>?
    private var isSuppressingAutosave: Bool = false
    private var hasBootstrapped: Bool = false

    private var hasInjectedClient: Bool = false

    /// Monotonic edit counter vs. last successfully persisted revision so edits made while a save
    /// is in flight are never mistakenly marked clean, and idle scenes never wake any timer.
    private var editRevision: UInt64 = 0
    private var savedEditRevision: UInt64 = 0
    private let autosaveDelayOverrideNanoseconds: UInt64?

    /// True whenever the active scene has unpersisted edits.
    public var hasUnsavedChanges: Bool {
        editRevision != savedEditRevision || sceneStore.isDirty
    }

    /// True only while a one-shot dirty-gated autosave timer is actively counting down.
    public var hasScheduledAutosaveTimer: Bool {
        autosaveTask != nil
    }

    // MARK: Initialization

    public init(
        sceneStore: SceneStore? = nil,
        userDefaults: UserDefaults = .standard,
        initialClient: (any StudioWorkspaceClient)? = nil,
        autosaveDelayOverrideNanoseconds: UInt64? = nil
    ) {
        self.sceneStore = sceneStore ?? SceneStore()
        self.userDefaults = userDefaults
        self.autosaveDelayOverrideNanoseconds = autosaveDelayOverrideNanoseconds

        let savedModeRaw = userDefaults.string(forKey: DefaultsKey.workspaceMode) ?? WorkspaceMode.local.rawValue
        let savedMode = WorkspaceMode(rawValue: savedModeRaw) ?? .local
        let savedURL = userDefaults.string(forKey: DefaultsKey.remoteServerURL) ?? Self.defaultRemoteURL
        let savedPencilOnly = userDefaults.object(forKey: DefaultsKey.applePencilOnly) as? Bool ?? true
        let savedGridRaw = userDefaults.object(forKey: DefaultsKey.gridMode) as? Int ?? Int(CanvasGridMode.dots.rawValue)
        let savedIntervalRaw = userDefaults.object(forKey: DefaultsKey.autosaveInterval) as? Int
        let savedInterval = savedIntervalRaw.flatMap(AutosaveInterval.init(rawValue:)) ?? .fiveSeconds
        let savedAppearanceRaw = userDefaults.string(forKey: DefaultsKey.appearanceMode) ?? StudioAppearanceMode.system.rawValue
        let savedAppearance = StudioAppearanceMode(rawValue: savedAppearanceRaw) ?? .system
        let savedDefaultBg = userDefaults.string(forKey: DefaultsKey.defaultCanvasBackgroundHex) ?? "#ffffff"

        self.workspaceMode = savedMode
        self.remoteServerURL = savedURL
        self.applePencilOnlyDrawing = savedPencilOnly
        self.gridMode = CanvasGridMode(rawValue: UInt32(savedGridRaw)) ?? .dots
        self.appearanceMode = savedAppearance
        self.defaultCanvasBackgroundHex = savedDefaultBg.isEmpty ? "#ffffff" : savedDefaultBg
        self.effectiveDarkMode = (savedAppearance == .dark)
        self.autosaveInterval = savedInterval

        let initialAIURL: URL
        if let initialClient {
            self.client = initialClient
            self.remoteClient = initialClient as? RemoteStudioClient
            self.hasInjectedClient = true
            initialAIURL = (initialClient as? LocalFileWorkspaceStore)?.rootURL ?? Self.localDocumentsWorkspaceURL()
        } else if savedMode == .remote, let remote = try? RemoteStudioClient(serverURLString: savedURL) {
            self.client = remote
            self.remoteClient = remote
            initialAIURL = Self.localDocumentsWorkspaceURL()
        } else {
            self.workspaceMode = .local
            // Resolve local Documents path synchronously (no main-thread iCloud IPC);
            // bootstrapIfNeeded() upgrades to the iCloud ubiquity container off-main-thread if enabled.
            let localURL = Self.localDocumentsWorkspaceURL()
            self.client = LocalFileWorkspaceStore(rootURL: localURL)
            self.remoteClient = nil
            initialAIURL = localURL
        }
        self.aiChat = AIChatViewModel(workspaceRootURL: initialAIURL, userDefaults: userDefaults)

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
                if !self.isSuppressingAutosave {
                    self.recordLocalEditAndScheduleAutosave()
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

    private static let sameDayTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .medium
        return formatter
    }()

    private static let otherDayDateTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private static let fullDateTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .medium
        return formatter
    }()

    /// Whether automatic periodic saving on edits is currently enabled.
    public var isAutosaveEnabled: Bool {
        autosaveInterval.isEnabled
    }

    /// Concise status text indicating whether Auto-Save is active and its interval.
    public var autosaveStatusBadgeText: String {
        if autosaveInterval.isEnabled {
            return "Auto-Save On (\(autosaveInterval.shortLabel))"
        }
        return "Auto-Save Off"
    }

    /// Formats `lastSavedAt` as a static wall-clock timestamp (zero periodic timers / zero idle CPU).
    /// Displays local time with seconds when saved today (e.g. `9:21:05 PM`), or date + time if earlier.
    public func formattedLastSavedTimestamp(
        referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> String? {
        guard let lastSavedAt else { return nil }
        if calendar.isDate(lastSavedAt, inSameDayAs: referenceDate) {
            return Self.sameDayTimeFormatter.string(from: lastSavedAt)
        }
        return Self.otherDayDateTimeFormatter.string(from: lastSavedAt)
    }

    /// Full local date and time string (with seconds) for tooltips, menus, and Settings.
    public var formattedLastSavedFullTimestamp: String? {
        guard let lastSavedAt else { return nil }
        return Self.fullDateTimeFormatter.string(from: lastSavedAt)
    }

    /// Human-readable summary for hover tooltips on the toolbar/status indicators.
    public var autosaveStatusSummary: String {
        let saveState: String
        if isSaving {
            saveState = "Saving…"
        } else if hasUnsavedChanges {
            if let ts = formattedLastSavedFullTimestamp {
                saveState = "Unsaved changes · Last saved \(ts)"
            } else {
                saveState = "Unsaved changes"
            }
        } else if let ts = formattedLastSavedFullTimestamp {
            saveState = "Last saved \(ts)"
        } else {
            saveState = "Not saved yet"
        }
        return "\(autosaveStatusBadgeText) · \(saveState)"
    }

    private static func dateFromEpochTimestamp(_ raw: UInt64) -> Date? {
        guard raw > 0 else { return nil }
        let seconds: TimeInterval = raw > 1_000_000_000_000
            ? TimeInterval(raw) / 1000.0
            : TimeInterval(raw)
        return Date(timeIntervalSince1970: seconds)
    }

    private func updateCachedSceneUpdatedAt(project: String, scene: String, updatedAt: UInt64) {
        guard updatedAt > 0,
              let projectIndex = projects.firstIndex(where: { $0.slug == project }),
              let sceneIndex = projects[projectIndex].scenes.firstIndex(where: { $0.slug == scene }) else {
            return
        }
        projects[projectIndex].scenes[sceneIndex].updatedAt = updatedAt
        projects[projectIndex].updatedAt = max(projects[projectIndex].updatedAt, updatedAt)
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
            await aiChat.updateWorkspaceRootURL(bestLocalURL)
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
            await aiChat.updateWorkspaceRootURL(localURL)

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
                    lastSavedAt = nil
                    isSuppressingAutosave = true
                    sceneStore.loadDocument(.empty())
                    isSuppressingAutosave = false
                    resetDirtyTrackingForCleanLoad()
                    await aiChat.syncActiveProject(projectSlug: firstProject.slug)
                } else {
                    selectedProjectSlug = nil
                    selectedSceneSlug = nil
                    lastSavedAt = nil
                    isSuppressingAutosave = true
                    sceneStore.loadDocument(.empty())
                    isSuppressingAutosave = false
                    resetDirtyTrackingForCleanLoad()
                    await aiChat.syncActiveProject(projectSlug: nil)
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

        let previousProject = currentProject
        do {
            let doc = try await client.getScene(project: project, scene: scene)
            selectedProjectSlug = project
            selectedSceneSlug = scene
            if let updatedAt = currentSceneMeta?.updatedAt {
                lastSavedAt = Self.dateFromEpochTimestamp(updatedAt)
            } else {
                lastSavedAt = nil
            }

            isSuppressingAutosave = true
            sceneStore.loadDocument(doc, resetHistory: true, preserveViewport: false)
            isSuppressingAutosave = false
            resetDirtyTrackingForCleanLoad()

            if viewportSize.width > 0 && viewportSize.height > 0 &&
                doc.appState.scrollX == nil && doc.appState.scrollY == nil {
                sceneStore.fitToContent(viewportSize: viewportSize)
            }

            await loadCompanionCode(project: project, scene: scene)
            await aiChat.syncActiveProject(
                projectSlug: project,
                previousProjectName: previousProject?.name,
                previousScenes: previousProject?.scenes ?? [],
                sceneLoader: previousProject.map { prev in
                    let prevSlug = prev.slug
                    return { [weak self] sceneSlug in
                        await self?.fetchSceneDocumentForAI(project: prevSlug, scene: sceneSlug)
                    }
                }
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Reads any scene document in the workspace for AI project-level summaries and dreaming.
    public func fetchSceneDocumentForAI(project: String, scene: String) async -> ExcalidrawDocument? {
        try? await client.getScene(project: project, scene: scene)
    }

    /// Resolves `effectiveDarkMode` from `appearanceMode` and the host SwiftUI `ColorScheme`.
    public func syncEffectiveDarkMode(systemColorScheme: ColorScheme) {
        let resolved: Bool
        switch appearanceMode {
        case .system: resolved = (systemColorScheme == .dark)
        case .light: resolved = false
        case .dark: resolved = true
        }
        if effectiveDarkMode != resolved {
            effectiveDarkMode = resolved
        }
    }

    /// Toggles directly between Light and Dark mode (used by the toolbar moon/sun button and menu command).
    public func toggleDarkMode() {
        appearanceMode = effectiveDarkMode ? .light : .dark
    }

    /// Updates the current scene's background color and optionally persists it as the default for new scenes.
    public func setCanvasBackground(_ hex: String, setAsDefault: Bool = false) {
        sceneStore.setViewBackgroundColor(hex)
        if setAsDefault {
            defaultCanvasBackgroundHex = hex
        }
        scheduleDebouncedAutosave()
    }

    private func makeNewSceneDocument() -> ExcalidrawDocument {
        var doc = ExcalidrawDocument.empty()
        doc.appState.viewBackgroundColor = defaultCanvasBackgroundHex
        return doc
    }

    public func createProject(name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        errorMessage = nil

        do {
            let created = try await client.createProject(name: trimmed)
            let sceneMeta = try await client.createScene(
                project: created.slug,
                name: "Main Scene",
                document: makeNewSceneDocument()
            )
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
                lastSavedAt = nil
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
                document: makeNewSceneDocument()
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
                lastSavedAt = nil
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

    // MARK: Dirty-Gated Atomic Autosave (Default 5s; Zero Timers / Zero Writes When Idle)

    private func effectiveAutosaveNanoseconds() -> UInt64? {
        guard autosaveInterval != .off else { return nil }
        return autosaveDelayOverrideNanoseconds ?? autosaveInterval.nanoseconds
    }

    private func resetDirtyTrackingForCleanLoad() {
        let wasDirty = (editRevision != savedEditRevision)
        autosaveTask?.cancel()
        autosaveTask = nil
        savedEditRevision = editRevision
        if wasDirty {
            objectWillChange.send()
        }
    }

    private func recordLocalEditAndScheduleAutosave() {
        let wasClean = (editRevision == savedEditRevision)
        editRevision &+= 1
        if wasClean {
            objectWillChange.send()
        }
        scheduleAutosaveIfNeeded()
    }

    private func rescheduleAutosaveForIntervalChange() {
        autosaveTask?.cancel()
        autosaveTask = nil
        if hasUnsavedChanges {
            scheduleAutosaveIfNeeded()
        }
    }

    /// Marks the active scene as having a local edit and ensures a single one-shot autosave
    /// countdown is running (never spawning redundant timers and never running when idle).
    public func scheduleDebouncedAutosave() {
        recordLocalEditAndScheduleAutosave()
    }

    private func scheduleAutosaveIfNeeded() {
        guard selectedProjectSlug != nil,
              selectedSceneSlug != nil,
              hasUnsavedChanges,
              !isSaving,
              let delayNs = effectiveAutosaveNanoseconds() else {
            return
        }
        // Dirty-gated leading-edge timer: if a 5s countdown is already running, let it finish
        // rather than resetting forever during continuous editing. Once saved & idle, no timer exists.
        guard autosaveTask == nil else { return }

        autosaveTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: delayNs)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.autosaveTask = nil
            guard self.hasUnsavedChanges else { return }
            await self.performSaveNow(force: false)
        }
    }

    /// Flushes any pending unsaved changes immediately (no-op with zero I/O when idle/clean).
    public func flushPendingAutosave() async {
        autosaveTask?.cancel()
        autosaveTask = nil
        if let activeSave = inFlightSaveTask {
            await activeSave.value
        }
        guard hasUnsavedChanges else { return }
        await performSaveNow(force: false)
    }

    /// Saves the active scene immediately (e.g. `⌘S`). When `force` is `false`, skips I/O if idle.
    public func performSaveNow(force: Bool = true) async {
        guard let project = selectedProjectSlug,
              let scene = selectedSceneSlug else {
            return
        }
        guard force || hasUnsavedChanges else { return }
        if let activeSave = inFlightSaveTask {
            await activeSave.value
            guard force || hasUnsavedChanges else { return }
        }

        autosaveTask?.cancel()
        autosaveTask = nil

        let task = Task { @MainActor in
            isSaving = true

            let targetRevision = editRevision
            let snapshot = sceneStore.exportDocumentWithCurrentCamera()
            let mmd = mermaidCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : mermaidCode
            let puml = plantUMLCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : plantUMLCode

            var saveSucceeded = false
            do {
                let result = try await client.saveScene(
                    project: project,
                    scene: scene,
                    document: snapshot,
                    mermaid: mmd,
                    plantuml: puml
                )
                let savedAt = Date()
                savedEditRevision = max(savedEditRevision, targetRevision)
                lastSavedAt = savedAt
                let updatedEpoch: UInt64 = result.updatedAt > 0
                    ? result.updatedAt
                    : UInt64(max(0, savedAt.timeIntervalSince1970))
                updateCachedSceneUpdatedAt(project: project, scene: scene, updatedAt: updatedEpoch)
                saveSucceeded = true
            } catch {
                errorMessage = "Save failed: \(error.localizedDescription)"
            }

            isSaving = false
            inFlightSaveTask = nil

            if saveSucceeded {
                if editRevision == savedEditRevision {
                    sceneStore.markSaved()
                } else {
                    // User made another edit while `saveScene` was awaiting: stay dirty and schedule
                    // one trailing autosave so the mid-save edit is never lost.
                    scheduleAutosaveIfNeeded()
                }
            }
        }
        inFlightSaveTask = task
        await task.value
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
                        lastSavedAt = nil
                        isSuppressingAutosave = true
                        sceneStore.loadDocument(.empty())
                        isSuppressingAutosave = false
                        resetDirtyTrackingForCleanLoad()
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
                resetDirtyTrackingForCleanLoad()
                isSuppressingAutosave = true
                sceneStore.applyRemoteDocument(remoteDoc, preserveViewport: true)
                isSuppressingAutosave = false
                resetDirtyTrackingForCleanLoad()
                let remoteSavedAt = Self.dateFromEpochTimestamp(event.updatedAt) ?? Date()
                lastSavedAt = remoteSavedAt
                let remoteEpoch = event.updatedAt > 0
                    ? event.updatedAt
                    : UInt64(max(0, remoteSavedAt.timeIntervalSince1970))
                updateCachedSceneUpdatedAt(project: activeProject, scene: activeScene, updatedAt: remoteEpoch)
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

    private static func isTextContainer(_ type: ElementType) -> Bool {
        type == .rectangle || type == .diamond || type == .ellipse || type == .arrow || type == .line
    }

    /// Computes horizontal & vertical inner text padding matching `Tessellator.resolveTextLayout`.
    static func containerInnerPadding(for type: ElementType, bounds: CGRect) -> (padX: CGFloat, padY: CGFloat) {
        switch type {
        case .diamond:
            return (max(bounds.width * 0.22, 8), max(bounds.height * 0.22, 6))
        case .ellipse:
            return (max(bounds.width * 0.14, 8), max(bounds.height * 0.14, 6))
        default:
            return (min(10, bounds.width * 0.15), min(8, bounds.height * 0.15))
        }
    }

    public func beginTextEdit(at scenePoint: CGPoint, targetElement: ExcalidrawElement? = nil) {
        // Commit any active text edit cleanly before starting another.
        if inlineTextSession != nil {
            commitInlineTextEdit()
        }

        if let target = targetElement {
            if target.type == .text {
                if let cid = target.containerId,
                   let container = sceneStore.document.element(withID: cid),
                   !container.isDeleted {
                    startContainerTextEdit(container: container, existingLabel: target)
                    return
                }
                sceneStore.selectElement(id: target.id, additive: false)
                inlineTextSession = InlineTextEditSession(
                    textElementID: target.id,
                    containerElementID: nil,
                    containerBounds: nil,
                    containerType: nil,
                    containerAngle: target.angle,
                    scenePoint: CGPoint(x: target.x, y: target.y),
                    text: target.text ?? "",
                    fontSize: target.fontSize ?? sceneStore.activeFontSize,
                    fontFamily: target.fontFamily ?? 5,
                    textColorHex: target.strokeColor,
                    textAlign: TextAlign(rawValue: (target.textAlign ?? "left").lowercased()) ?? .left
                )
                return
            }

            if Self.isTextContainer(target.type) {
                let existingLabel = sceneStore.document.activeElements.first(where: {
                    $0.type == .text && $0.containerId == target.id
                })
                startContainerTextEdit(container: target, existingLabel: existingLabel)
                return
            }
        }

        sceneStore.clearSelection()
        inlineTextSession = InlineTextEditSession(
            textElementID: nil,
            containerElementID: nil,
            containerBounds: nil,
            containerType: nil,
            containerAngle: 0,
            scenePoint: scenePoint,
            text: "",
            fontSize: sceneStore.activeFontSize,
            fontFamily: 5,
            textColorHex: sceneStore.activeStrokeColor,
            textAlign: .left
        )
    }

    private func startContainerTextEdit(
        container: ExcalidrawElement,
        existingLabel: ExcalidrawElement?
    ) {
        sceneStore.selectElement(id: container.id, additive: false)
        let isLinear = container.type == .arrow || container.type == .line
        let box = ElementGeometry.boundingBox(of: container)
        let center = isLinear
            ? Tessellator.polylineMidpoint(of: container)
            : CGPoint(x: box.midX, y: box.midY)

        inlineTextSession = InlineTextEditSession(
            textElementID: existingLabel?.id,
            containerElementID: container.id,
            containerBounds: isLinear ? nil : box,
            containerType: container.type,
            containerAngle: isLinear ? 0 : container.angle,
            scenePoint: center,
            text: existingLabel?.text ?? "",
            fontSize: existingLabel?.fontSize ?? sceneStore.activeFontSize,
            fontFamily: existingLabel?.fontFamily ?? 5,
            textColorHex: existingLabel?.strokeColor ?? container.strokeColor,
            textAlign: .center
        )
    }

    private static func measureTextAccurate(
        _ text: String,
        fontFamily: Int,
        fontSize: Double,
        textAlign: TextAlign,
        maxWidth: CGFloat?
    ) -> CGSize {
        let cgColor = ColorParser.cgColor(from: SIMD4<Float>(0, 0, 0, 1))
        let attr = ExcalidrawTypography.attributedString(
            text: text,
            fontFamily: fontFamily,
            fontSize: CGFloat(max(fontSize, 4.0)),
            color: cgColor,
            textAlign: textAlign.rawValue,
            lineHeightMultiplier: 1.25
        )
        return ExcalidrawTypography.measure(attributedString: attr, maxWidth: maxWidth)
    }

    public func commitInlineTextEdit() {
        guard let session = inlineTextSession else { return }
        inlineTextSession = nil

        let trimmed = session.text.trimmingCharacters(in: .whitespacesAndNewlines)

        if let existingID = session.textElementID {
            if trimmed.isEmpty {
                sceneStore.deleteElements(ids: [existingID])
                scheduleDebouncedAutosave()
                return
            }

            if let cid = session.containerElementID,
               let container = sceneStore.document.element(withID: cid),
               !container.isDeleted {
                let isLinear = container.type == .arrow || container.type == .line
                var box = ElementGeometry.boundingBox(of: container)
                let padding = Self.containerInnerPadding(for: container.type, bounds: box)
                let wrapWidth: CGFloat? = isLinear ? nil : max(box.width - padding.padX * 2.0, 16.0)
                let measured = Self.measureTextAccurate(
                    session.text,
                    fontFamily: session.fontFamily,
                    fontSize: session.fontSize,
                    textAlign: .center,
                    maxWidth: wrapWidth
                )

                sceneStore.beginInteractiveEdit()
                if !isLinear {
                    let requiredH = ceil(measured.height + padding.padY * 2.0)
                    if requiredH > box.height {
                        box = CGRect(x: box.minX, y: box.minY, width: box.width, height: requiredH)
                        sceneStore.resizeElement(id: cid, newBounds: box, recordHistory: false)
                    }
                }
                let center = isLinear
                    ? Tessellator.polylineMidpoint(of: container)
                    : CGPoint(x: box.midX, y: box.midY)
                sceneStore.mutateElement(id: existingID, recordHistory: false) { el in
                    el.text = session.text
                    el.originalText = session.text
                    el.fontSize = session.fontSize
                    el.fontFamily = session.fontFamily
                    el.textAlign = TextAlign.center.rawValue
                    el.verticalAlign = VerticalAlign.middle.rawValue
                    el.width = Double(measured.width)
                    el.height = Double(measured.height)
                    el.x = Double(center.x) - el.width * 0.5
                    el.y = Double(center.y) - el.height * 0.5
                }
                sceneStore.endInteractiveEdit()
                scheduleDebouncedAutosave()
                return
            }

            let measured = Self.measureTextAccurate(
                session.text,
                fontFamily: session.fontFamily,
                fontSize: session.fontSize,
                textAlign: session.textAlign,
                maxWidth: nil
            )
            sceneStore.mutateElement(id: existingID) { el in
                el.text = session.text
                el.originalText = session.text
                el.fontSize = session.fontSize
                el.fontFamily = session.fontFamily
                el.width = Double(measured.width)
                el.height = Double(measured.height)
            }
            scheduleDebouncedAutosave()
            return
        }

        guard !trimmed.isEmpty else { return }

        if let containerID = session.containerElementID,
           let container = sceneStore.document.element(withID: containerID),
           !container.isDeleted {
            let isLinear = container.type == .arrow || container.type == .line
            var box = ElementGeometry.boundingBox(of: container)
            let padding = Self.containerInnerPadding(for: container.type, bounds: box)
            let wrapWidth: CGFloat? = isLinear ? nil : max(box.width - padding.padX * 2.0, 16.0)
            let measured = Self.measureTextAccurate(
                session.text,
                fontFamily: session.fontFamily,
                fontSize: session.fontSize,
                textAlign: .center,
                maxWidth: wrapWidth
            )

            sceneStore.beginInteractiveEdit()
            if !isLinear {
                let requiredH = ceil(measured.height + padding.padY * 2.0)
                if requiredH > box.height {
                    box = CGRect(x: box.minX, y: box.minY, width: box.width, height: requiredH)
                    sceneStore.resizeElement(id: containerID, newBounds: box, recordHistory: false)
                }
            }

            let center = isLinear
                ? Tessellator.polylineMidpoint(of: container)
                : CGPoint(x: box.midX, y: box.midY)
            let label = ExcalidrawElement.makeText(
                text: session.text,
                x: Double(center.x) - Double(measured.width) * 0.5,
                y: Double(center.y) - Double(measured.height) * 0.5,
                width: Double(measured.width),
                height: Double(measured.height),
                strokeColor: session.textColorHex,
                fontSize: session.fontSize,
                fontFamily: session.fontFamily,
                textAlign: TextAlign.center.rawValue,
                verticalAlign: VerticalAlign.middle.rawValue,
                containerId: containerID
            )
            sceneStore.addElement(label, select: false, recordHistory: false)
            sceneStore.mutateElement(id: containerID, recordHistory: false) { el in
                var bound = el.boundElements ?? []
                if !bound.contains(where: { $0.id == label.id }) {
                    bound.append(BoundElement(id: label.id, type: "text"))
                    el.boundElements = bound
                }
            }
            sceneStore.selectElement(id: containerID, additive: false)
            sceneStore.endInteractiveEdit()
            scheduleDebouncedAutosave()
        } else {
            let measured = Self.measureTextAccurate(
                session.text,
                fontFamily: session.fontFamily,
                fontSize: session.fontSize,
                textAlign: session.textAlign,
                maxWidth: nil
            )
            let textEl = ExcalidrawElement.makeText(
                text: session.text,
                x: Double(session.scenePoint.x),
                y: Double(session.scenePoint.y),
                width: Double(measured.width),
                height: Double(measured.height),
                strokeColor: session.textColorHex,
                fontSize: session.fontSize,
                fontFamily: session.fontFamily,
                textAlign: session.textAlign.rawValue,
                opacity: sceneStore.activeOpacity
            )
            sceneStore.addElement(textEl, select: true)
            scheduleDebouncedAutosave()
        }
    }

    public func cancelInlineTextEdit() {
        inlineTextSession = nil
    }

    // MARK: Clipboard (Copy / Cut / Paste — Shapes, Bound Labels, Arrows & Plain Text)

    #if canImport(AppKit)
    private static let excalidrawPasteboardType = NSPasteboard.PasteboardType("dev.excalidraw.studio.clipboard")
    #endif

    private var currentSceneKey: String {
        "\(selectedProjectSlug ?? "")/\(selectedSceneSlug ?? "")"
    }

    public var canPasteFromClipboard: Bool {
        #if canImport(AppKit)
        let pb = NSPasteboard.general
        if pb.data(forType: Self.excalidrawPasteboardType) != nil {
            return true
        }
        if let str = pb.string(forType: .string), !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return false
        #elseif canImport(UIKit)
        return UIPasteboard.general.hasStrings
        #else
        return false
        #endif
    }

    /// Copies the selected shapes/text (including bound labels, connecting arrows, and image files)
    /// to the system clipboard in web-Excalidraw-compatible `excalidraw/clipboard` JSON format.
    @discardableResult
    public func copySelectedElements() -> Bool {
        guard let data = sceneStore.encodeSelectedElementsToClipboardJSON(),
              let jsonString = String(data: data, encoding: .utf8) else {
            return false
        }
        writeClipboardData(data, stringRepresentation: jsonString)
        lastClipboardSignature = jsonString
        lastCopiedSceneKey = currentSceneKey
        consecutivePasteCount = 0
        return true
    }

    /// Cuts the selected shapes/text to the system clipboard in a single undoable step.
    @discardableResult
    public func cutSelectedElements() -> Bool {
        guard let data = sceneStore.cutSelectedElementsToClipboardJSON(),
              let jsonString = String(data: data, encoding: .utf8) else {
            return false
        }
        writeClipboardData(data, stringRepresentation: jsonString)
        lastClipboardSignature = jsonString
        lastCopiedSceneKey = currentSceneKey
        consecutivePasteCount = 0
        scheduleDebouncedAutosave()
        return true
    }

    /// Pastes Excalidraw elements (from Excalidraw Studio or web Excalidraw) or plain text
    /// from the system clipboard onto the active canvas.
    @discardableResult
    public func pasteFromClipboard(at targetScenePoint: CGPoint? = nil) -> Bool {
        let (rawData, rawString) = readClipboardPayload()

        // 1. Try decoding Excalidraw clipboard JSON (from dedicated type or UTF-8 string).
        let jsonData = rawData ?? rawString?.data(using: .utf8)
        if let jsonData, let payload = SceneStore.decodeClipboardPayload(from: jsonData) {
            let signature = rawString ?? String(data: jsonData, encoding: .utf8) ?? ""
            let sameClipboard = (signature == lastClipboardSignature)
            let sameScene = (lastCopiedSceneKey == currentSceneKey)
            if sameClipboard {
                consecutivePasteCount += 1
            } else {
                lastClipboardSignature = signature
                lastCopiedSceneKey = nil
                consecutivePasteCount = 1
            }

            let pastedCenter: CGPoint?
            let offset: CGVector
            if let explicitPoint = targetScenePoint {
                pastedCenter = explicitPoint
                offset = .zero
            } else if sameClipboard && sameScene {
                // Cascade diagonal offset (+24, +24 per consecutive paste in the same scene).
                let step = CGFloat(consecutivePasteCount) * 24.0
                pastedCenter = nil
                offset = CGVector(dx: step, dy: step)
            } else {
                // Pasting into a different scene or from web Excalidraw -> center in current viewport.
                pastedCenter = viewportCenterScenePoint()
                offset = .zero
            }

            let pasted = sceneStore.pasteClipboardPayload(payload, at: pastedCenter, offset: offset)
            if !pasted.isEmpty {
                sceneStore.activeTool = .select
                scheduleDebouncedAutosave()
                return true
            }
            return false
        }

        // 2. Fallback: paste plain text as a new standalone Excalidraw text element.
        if let text = rawString, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            let measured = Self.measureTextAccurate(
                normalized,
                fontFamily: 5,
                fontSize: sceneStore.activeFontSize,
                textAlign: .left,
                maxWidth: nil
            )
            let anchor = targetScenePoint ?? viewportCenterScenePoint()
            if sceneStore.pastePlainText(normalized, at: anchor, measuredSize: measured) != nil {
                sceneStore.activeTool = .select
                scheduleDebouncedAutosave()
                return true
            }
        }

        return false
    }

    private func viewportCenterScenePoint() -> CGPoint {
        let w = viewportSize.width > 0 ? viewportSize.width : 1024
        let h = viewportSize.height > 0 ? viewportSize.height : 768
        return sceneStore.camera.screenToScene(CGPoint(x: w * 0.5, y: h * 0.5))
    }

    private func writeClipboardData(_ data: Data, stringRepresentation: String) {
        #if canImport(AppKit)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.declareTypes([Self.excalidrawPasteboardType, .string], owner: nil)
        pb.setData(data, forType: Self.excalidrawPasteboardType)
        pb.setString(stringRepresentation, forType: .string)
        #elseif canImport(UIKit)
        UIPasteboard.general.string = stringRepresentation
        #endif
    }

    private func readClipboardPayload() -> (Data?, String?) {
        #if canImport(AppKit)
        let pb = NSPasteboard.general
        let customData = pb.data(forType: Self.excalidrawPasteboardType)
        let stringValue = pb.string(forType: .string)
        return (customData, stringValue)
        #elseif canImport(UIKit)
        let stringValue = UIPasteboard.general.string
        return (nil, stringValue)
        #else
        return (nil, nil)
        #endif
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
            guard let pngData = CanvasSnapshotRenderer.renderPNG(
                document: snapshot,
                scale: 2.0,
                padding: 32.0,
                darkMode: effectiveDarkMode
            ) else {
                throw WorkspaceViewModelError.snapshotRenderFailed
            }
            return ExportedFilePayload(filename: filename, data: pngData, mimeType: format.mimeType)

        case .svg:
            let svg = CanvasSnapshotRenderer.renderSVG(
                document: snapshot,
                padding: 32.0,
                darkMode: effectiveDarkMode
            )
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
