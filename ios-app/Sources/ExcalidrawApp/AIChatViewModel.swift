import CoreGraphics
import ExcalidrawAI
import ExcalidrawCore
import ExcalidrawRenderer
import ExcalidrawSync
import Foundation
import SwiftUI

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

public enum AIChatDrawerTab: String, CaseIterable, Identifiable, Sendable {
    case chat
    case memory

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .chat: return "Chat"
        case .memory: return "Memory"
        }
    }
}

/// MainActor coordinator for Excalidraw Studio's opt-in AI Chat drawer:
/// manages toggle state, provider settings & Keychain API keys, multi-conversation persistence,
/// auto-titling, selection & Circle-to-Quote (lasso) quoting, one-click Apply-to-Canvas proposals,
/// and dirty-gated long-term memory ("dreaming").
@MainActor
public final class AIChatViewModel: ObservableObject {

    private enum DefaultsKey {
        static let enabled = "excalidraw.studio.aiChat.enabled"
        static let drawerOpen = "excalidraw.studio.aiChat.drawerOpen"
        static let settings = "excalidraw.studio.aiChat.settings"
    }

    private let userDefaults: UserDefaults
    private let orchestrator: AIProviderOrchestrator
    private var store: AIConversationStore
    private var dreamingEngine: DreamingEngine

    // MARK: - Feature Toggle & Drawer State

    @Published public var isEnabled: Bool {
        didSet {
            userDefaults.set(isEnabled, forKey: DefaultsKey.enabled)
            if !isEnabled {
                isDrawerOpen = false
                isLassoQuoteActive = false
                highlightedQuoteRect = nil
                stopStreaming()
                let orch = orchestrator
                let dream = dreamingEngine
                Task {
                    await dream.cancelScheduledDream()
                    await orch.shutdownAll()
                }
            } else {
                isDrawerOpen = true
                Task {
                    await refreshHealth()
                }
            }
        }
    }

    @Published public var isDrawerOpen: Bool {
        didSet {
            userDefaults.set(isDrawerOpen, forKey: DefaultsKey.drawerOpen)
        }
    }

    @Published public var activeTab: AIChatDrawerTab = .chat
    @Published public var settings: AIProviderSettings {
        didSet {
            persistSettings()
            if isEnabled && settings.dreamMode != .autoOnIdle {
                let dream = dreamingEngine
                Task { await dream.cancelScheduledDream() }
            }
        }
    }

    @Published public private(set) var providerHealth: AIProviderHealth?
    @Published public private(set) var isCheckingHealth: Bool = false
    @Published public private(set) var savedAPIKeyStatus: [AIProviderKind: Bool] = [:]

    // MARK: - Conversations & Composer State

    @Published public private(set) var activeProjectSlug: String?
    @Published public private(set) var conversations: [AIConversationSummary] = []
    @Published public private(set) var activeConversation: AIConversation?
    @Published public var conversationSearchQuery: String = ""
    @Published public private(set) var isLoadingExternalHistory: Bool = false
    @Published public private(set) var externalSessions: [ExternalSessionSummary] = []
    @Published public private(set) var isLoadingExternalSessions: Bool = false
    @Published public var externalSessionSearchQuery: String = ""

    @Published public var draftText: String = ""
    @Published public var pendingQuotes: [DiagramQuote] = []
    @Published public private(set) var quoteCropCache: [String: Data] = [:]
    @Published public var isLassoQuoteActive: Bool = false
    @Published public var highlightedQuoteRect: CGRect?

    @Published public private(set) var isStreaming: Bool = false
    @Published public private(set) var streamingText: String = ""
    @Published public private(set) var streamingThinking: String = ""
    @Published public var errorMessage: String?

    // MARK: - Long-Term Memory ("Dreaming") State

    @Published public private(set) var memorySnapshot: AIMemorySnapshot = AIMemorySnapshot()
    @Published public private(set) var isDreaming: Bool = false
    @Published public private(set) var lastDreamStatus: String?

    private var activeTurnID: UUID?
    private var activeStreamTask: Task<Void, Never>?
    private var highlightClearTask: Task<Void, Never>?

    public init(
        workspaceRootURL: URL,
        userDefaults: UserDefaults = .standard,
        orchestrator: AIProviderOrchestrator = AIProviderOrchestrator()
    ) {
        self.userDefaults = userDefaults
        self.orchestrator = orchestrator
        let initialStore = AIConversationStore(rootURL: workspaceRootURL)
        self.store = initialStore
        self.dreamingEngine = DreamingEngine(store: initialStore, orchestrator: orchestrator)

        let savedEnabled = userDefaults.object(forKey: DefaultsKey.enabled) as? Bool ?? false
        let savedDrawerOpen = userDefaults.object(forKey: DefaultsKey.drawerOpen) as? Bool ?? false
        let loadedSettings: AIProviderSettings
        if let rawData = userDefaults.data(forKey: DefaultsKey.settings),
           let decoded = try? JSONDecoder().decode(AIProviderSettings.self, from: rawData) {
            loadedSettings = decoded
        } else {
            loadedSettings = AIProviderSettings()
        }

        self.isEnabled = savedEnabled
        self.isDrawerOpen = savedEnabled && savedDrawerOpen
        self.settings = loadedSettings

        Task {
            await self.refreshSavedAPIKeyFlags()
            if savedEnabled {
                await self.refreshHealth()
            }
        }
    }

    // MARK: - Workspace Root & Project Synchronization

    public func updateWorkspaceRootURL(_ url: URL) async {
        let standardized = url.standardizedFileURL
        guard store.rootURL != standardized else { return }
        await dreamingEngine.cancelScheduledDream()
        let nextStore = AIConversationStore(rootURL: standardized)
        self.store = nextStore
        self.dreamingEngine = DreamingEngine(store: nextStore, orchestrator: orchestrator)
        if let project = activeProjectSlug {
            await loadProjectState(project: project)
        }
    }

    public func syncActiveProject(
        projectSlug: String?,
        previousProjectName: String? = nil,
        previousScenes: [SceneMeta] = [],
        sceneLoader: (@Sendable (String) async -> ExcalidrawDocument?)? = nil
    ) async {
        let previousProject = activeProjectSlug
        if let prev = previousProject, prev != projectSlug,
           isEnabled, settings.dreamMode == .autoOnIdle,
           let loader = sceneLoader {
            // Dirty-gated consolidation on project switch (complete no-op if nothing undreamed).
            let currentSettings = settings
            let engine = dreamingEngine
            let prevName = previousProjectName ?? prev
            Task {
                _ = try? await engine.runDreamIfNeeded(
                    project: prev,
                    projectName: prevName,
                    scenes: previousScenes,
                    sceneLoader: loader,
                    settings: currentSettings,
                    force: false
                )
            }
        }

        guard projectSlug != activeProjectSlug || (projectSlug != nil && conversations.isEmpty) else {
            return
        }
        activeProjectSlug = projectSlug
        pendingQuotes = []
        isLassoQuoteActive = false
        highlightedQuoteRect = nil

        guard let projectSlug else {
            conversations = []
            activeConversation = nil
            memorySnapshot = AIMemorySnapshot()
            return
        }
        await loadProjectState(project: projectSlug)
    }

    private func loadProjectState(project: String) async {
        let list = await store.listConversations(project: project)
        conversations = list
        memorySnapshot = await store.loadMemorySnapshot(project: project)

        if let current = activeConversation, current.summary.projectSlug == project,
           let matchedSummary = list.first(where: { $0.id == current.id }) {
            await loadConversationForDisplay(matchedSummary)
        } else if let first = list.first {
            await loadConversationForDisplay(first)
        } else {
            activeConversation = nil
        }
    }

    private func loadConversationForDisplay(_ summary: AIConversationSummary) async {
        if summary.isExternallyLinked,
           let linkedProvider = summary.linkedProvider,
           let sessionID = summary.linkedSessionID {
            activeConversation = AIConversation(summary: summary, messages: [])
            isLoadingExternalHistory = true
            defer { isLoadingExternalHistory = false }

            let sidecar = await store.loadSidecar(project: summary.projectSlug, id: summary.id)
            do {
                let replayed = try await orchestrator.loadExternalSessionHistory(
                    provider: linkedProvider,
                    sessionID: sessionID,
                    preferredCwd: summary.linkedWorkingDirectory ?? activeProjectAIDirectoryURL.path,
                    conversationKey: "\(summary.projectSlug)::\(summary.id)",
                    settings: settings,
                    sidecar: sidecar
                )
                var updatedSummary = summary
                updatedSummary.messageCount = replayed.count
                let conv = AIConversation(summary: updatedSummary, messages: replayed)
                if activeConversation?.id == summary.id {
                    activeConversation = conv
                }
                await hydrateCropThumbnails(for: conv)
                if summary.messageCount != replayed.count {
                    persistConversationQuietly(conv)
                }
            } catch {
                errorMessage = "Could not load \(linkedProvider.shortBadgeName) session \(sessionID.prefix(8)): \(error.localizedDescription)"
            }
            return
        }

        do {
            let loaded = try await store.loadConversation(project: summary.projectSlug, id: summary.id)
            activeConversation = loaded
            await hydrateCropThumbnails(for: loaded)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Provider Settings & Keychain Helpers

    public func selectProvider(_ kind: AIProviderKind) {
        var next = settings
        next.providerKind = kind
        next.modelID = kind.defaultModelID
        next.apiBaseURL = kind.defaultBaseURL
        settings = next
        Task {
            await refreshHealth()
        }
    }

    public func saveAPIKey(_ key: String, for kind: AIProviderKind) async {
        do {
            try await orchestrator.saveAPIKey(key, for: kind)
            await refreshSavedAPIKeyFlags()
            if settings.providerKind == kind {
                await refreshHealth()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func hasAPIKey(for kind: AIProviderKind) -> Bool {
        savedAPIKeyStatus[kind] ?? false
    }

    public func refreshSavedAPIKeyFlags() async {
        var flags: [AIProviderKind: Bool] = [:]
        for kind in AIProviderKind.allCases where kind.requiresAPIKey {
            flags[kind] = await orchestrator.hasAPIKey(for: kind)
        }
        savedAPIKeyStatus = flags
    }

    public func refreshHealth() async {
        guard !isCheckingHealth else { return }
        isCheckingHealth = true
        defer { isCheckingHealth = false }
        let health = await orchestrator.healthCheck(settings: settings)
        providerHealth = health
        if health.provider == settings.providerKind,
           !health.availableModels.isEmpty,
           !health.availableModels.contains(where: { $0.id == settings.modelID }) {
            let preferred = health.availableModels.first(where: { $0.tier == .balanced })
                ?? health.availableModels.first
            if let preferred {
                settings.modelID = preferred.id
            }
        }
    }

    public var availableModelsForActiveProvider: [AIModelDescriptor] {
        if let health = providerHealth,
           health.provider == settings.providerKind,
           !health.availableModels.isEmpty {
            return health.availableModels
        }
        return settings.providerKind.suggestedModels
    }

    public var activeModelDisplayName: String {
        let currentID = settings.resolvedModelID
        if let match = availableModelsForActiveProvider.first(where: { $0.id == currentID }) {
            return match.displayName
        }
        return currentID
    }

    /// Directory on disk where the active project's conversations, quote PNG crops, and `MEMORY.md` are stored.
    public var activeProjectAIDirectoryURL: URL {
        if let project = activeProjectSlug {
            return store.projectAIDirURL(project: project)
        }
        return store.rootURL
    }

    public var globalMemoryDirectoryURL: URL {
        store.globalMemoryDirURL()
    }

    // MARK: - Multi-Conversation Management

    public var filteredConversations: [AIConversationSummary] {
        let q = conversationSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return conversations }
        return conversations.filter {
            $0.title.lowercased().contains(q)
                || ($0.primarySceneName?.lowercased().contains(q) ?? false)
        }
    }

    public func startNewConversation(projectSlug: String, sceneSlug: String?, sceneName: String?) async {
        stopStreaming()
        errorMessage = nil
        do {
            let created = try await store.createConversation(
                project: projectSlug,
                primarySceneSlug: sceneSlug,
                primarySceneName: sceneName
            )
            activeConversation = created
            conversations = await store.listConversations(project: projectSlug)
            activeTab = .chat
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public var filteredExternalSessions: [ExternalSessionSummary] {
        let q = externalSessionSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return externalSessions }
        return externalSessions.filter {
            $0.title.lowercased().contains(q)
                || $0.sessionID.lowercased().contains(q)
                || ($0.cwd?.lowercased().contains(q) ?? false)
        }
    }

    public func refreshExternalSessions() async {
        guard settings.providerKind.isCodingAgentCLI, !isLoadingExternalSessions else { return }
        isLoadingExternalSessions = true
        defer { isLoadingExternalSessions = false }
        do {
            externalSessions = try await orchestrator.listExternalSessions(settings: settings)
        } catch {
            errorMessage = "Could not list \(settings.providerKind.shortBadgeName) sessions: \(error.localizedDescription)"
        }
    }

    public func linkExternalSession(_ external: ExternalSessionSummary, workspaceVM: WorkspaceViewModel) async {
        guard let project = workspaceVM.selectedProjectSlug else { return }
        stopStreaming()
        errorMessage = nil
        do {
            let summary = try await store.linkExternalSession(
                project: project,
                external: external,
                primarySceneSlug: workspaceVM.selectedSceneSlug,
                primarySceneName: workspaceVM.activeSceneTitle
            )
            conversations = await store.listConversations(project: project)
            await loadConversationForDisplay(summary)
            activeTab = .chat
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func copyResumeCommand(for summary: AIConversationSummary) {
        guard let cmd = summary.resumeCLICommand else { return }
        #if canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        #elseif canImport(UIKit)
        UIPasteboard.general.string = cmd
        #endif
        lastDreamStatus = "Copied `\(cmd)`"
    }

    public func selectConversation(_ summary: AIConversationSummary, workspaceVM: WorkspaceViewModel? = nil) async {
        guard summary.id != activeConversation?.id else { return }
        stopStreaming()
        errorMessage = nil
        if let workspaceVM, isEnabled, settings.dreamMode == .autoOnIdle {
            scheduleDirtyDreamIfNeeded(in: workspaceVM, delaySeconds: 4.0)
        }
        await loadConversationForDisplay(summary)
        activeTab = .chat
    }

    public func renameConversation(id: String, newTitle: String) async {
        guard let project = activeProjectSlug else { return }
        do {
            if let updated = try await store.renameConversation(project: project, id: id, newTitle: newTitle, userEdited: true) {
                if activeConversation?.id == id {
                    activeConversation?.summary = updated
                }
                conversations = await store.listConversations(project: project)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func togglePinConversation(id: String) async {
        guard let project = activeProjectSlug else { return }
        do {
            let updated = try await store.togglePinConversation(project: project, id: id)
            if activeConversation?.id == id {
                activeConversation?.summary = updated
            }
            conversations = await store.listConversations(project: project)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func deleteConversation(id: String) async {
        guard let project = activeProjectSlug else { return }
        if activeConversation?.id == id {
            stopStreaming()
        }
        do {
            try await store.deleteConversation(project: project, id: id)
            conversations = await store.listConversations(project: project)
            if activeConversation?.id == id {
                if let next = conversations.first {
                    await loadConversationForDisplay(next)
                } else {
                    activeConversation = nil
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Selection & Circle-to-Quote

    public func toggleLassoQuoteMode() {
        guard isEnabled else { return }
        isLassoQuoteActive.toggle()
        if isLassoQuoteActive {
            isDrawerOpen = true
            activeTab = .chat
        }
    }

    public func cancelLassoQuoteMode() {
        isLassoQuoteActive = false
    }

    public func quoteCurrentSelection(from workspaceVM: WorkspaceViewModel) {
        guard isEnabled,
              let project = workspaceVM.selectedProjectSlug,
              let sceneSlug = workspaceVM.selectedSceneSlug else { return }
        let selectedIDs = workspaceVM.sceneStore.selectedElementIDs
        guard !selectedIDs.isEmpty else { return }

        guard var captured = DiagramContextBuilder.makeSelectionQuote(
            document: workspaceVM.sceneStore.document,
            elementIDs: selectedIDs,
            projectSlug: project,
            sceneSlug: sceneSlug,
            sceneName: workspaceVM.activeSceneTitle,
            darkMode: workspaceVM.effectiveDarkMode
        ) else { return }

        isDrawerOpen = true
        activeTab = .chat
        attachQuote(&captured.quote, cropPNG: captured.cropPNG, project: project)
    }

    public func captureLassoQuote(points: [CGPoint], from workspaceVM: WorkspaceViewModel) {
        isLassoQuoteActive = false
        guard isEnabled,
              let project = workspaceVM.selectedProjectSlug,
              let sceneSlug = workspaceVM.selectedSceneSlug else { return }

        guard var captured = DiagramContextBuilder.makeLassoQuote(
            document: workspaceVM.sceneStore.document,
            lassoPoints: points,
            projectSlug: project,
            sceneSlug: sceneSlug,
            sceneName: workspaceVM.activeSceneTitle,
            darkMode: workspaceVM.effectiveDarkMode
        ) else { return }

        isDrawerOpen = true
        activeTab = .chat
        attachQuote(&captured.quote, cropPNG: captured.cropPNG, project: project)
        pulseHighlight(rect: captured.quote.boundingBox.cgRect)
    }

    public func removePendingQuote(id: String) {
        pendingQuotes.removeAll { $0.id == id }
    }

    public func focusQuoteOnCanvas(_ quote: DiagramQuote, in workspaceVM: WorkspaceViewModel) {
        Task {
            if workspaceVM.selectedProjectSlug != quote.projectSlug || workspaceVM.selectedSceneSlug != quote.sceneSlug {
                await workspaceVM.openScene(project: quote.projectSlug, scene: quote.sceneSlug)
            }
            let validIDs = Set(quote.elementIDs).intersection(Set(workspaceVM.sceneStore.document.activeElements.map(\.id)))
            if !validIDs.isEmpty {
                workspaceVM.sceneStore.selectedElementIDs = validIDs
            }
            let rect = quote.boundingBox.cgRect
            if !rect.isNull && !rect.isEmpty {
                let viewport = workspaceVM.viewportSize
                if viewport.width > 40 && viewport.height > 40 {
                    var cam = workspaceVM.sceneStore.camera
                    let targetZoom = max(0.35, min(cam.zoom, min(
                        Double(viewport.width * 0.55) / max(Double(rect.width), 80.0),
                        Double(viewport.height * 0.55) / max(Double(rect.height), 80.0)
                    )))
                    cam.zoom = max(0.25, min(2.5, targetZoom))
                    cam.scrollX = Double(viewport.width) / (2.0 * cam.zoom) - Double(rect.midX)
                    cam.scrollY = Double(viewport.height) / (2.0 * cam.zoom) - Double(rect.midY)
                    workspaceVM.sceneStore.camera = cam
                }
                pulseHighlight(rect: rect)
            }
        }
    }

    public func pulseHighlight(rect: CGRect, durationSeconds: TimeInterval = 2.2) {
        highlightClearTask?.cancel()
        highlightedQuoteRect = rect
        highlightClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(durationSeconds * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.highlightedQuoteRect = nil
        }
    }

    // MARK: - Send Message, Streaming & Auto-Titling

    public func sendMessage(in workspaceVM: WorkspaceViewModel) async {
        guard isEnabled, !isStreaming else { return }
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !pendingQuotes.isEmpty else { return }
        guard let project = workspaceVM.selectedProjectSlug else {
            errorMessage = "Open a project before chatting with AI."
            return
        }

        errorMessage = nil
        activeProjectSlug = project

        if activeConversation == nil || activeConversation?.summary.projectSlug != project {
            await startNewConversation(
                projectSlug: project,
                sceneSlug: workspaceVM.selectedSceneSlug,
                sceneName: workspaceVM.activeSceneTitle
            )
        }
        guard var conversation = activeConversation else { return }

        let attachedQuotes = pendingQuotes
        let effectivePrompt = trimmed.isEmpty
            ? "Analyze the quoted diagram region and suggest improvements."
            : trimmed

        let priorHistory: [AIHistoryMessage] = conversation.messages
            .filter { !$0.isError }
            .suffix(12)
            .map { AIHistoryMessage(role: $0.role, content: $0.content) }

        let userMessage = AIChatMessage(
            role: .user,
            content: effectivePrompt,
            quotes: attachedQuotes
        )
        conversation.messages.append(userMessage)
        conversation.summary.updatedAt = Date().timeIntervalSince1970
        conversation.summary.messageCount = conversation.messages.count

        let isFirstExchange = (conversation.messages.count == 1) && !conversation.summary.isTitleUserEdited
        if isFirstExchange && conversation.summary.title == "New Conversation" {
            conversation.summary.title = DiagramContextBuilder.fallbackTitle(
                fromUserPrompt: effectivePrompt,
                quotes: attachedQuotes
            )
        }

        activeConversation = conversation
        draftText = ""
        pendingQuotes = []
        persistConversationQuietly(conversation)

        // Assemble fresh diagram + project + memory context.
        let latestMemory = await store.loadMemorySnapshot(project: project)
        memorySnapshot = latestMemory

        let sceneDigest = DiagramContextBuilder.buildSceneDigest(
            document: workspaceVM.sceneStore.document,
            sceneName: workspaceVM.activeSceneTitle,
            companionMermaid: workspaceVM.mermaidCode,
            companionPlantUML: workspaceVM.plantUMLCode
        )
        let projectName = workspaceVM.currentProject?.name ?? project
        let projectScenes = workspaceVM.currentProject?.scenes ?? []

        let systemPrompt = DiagramContextBuilder.buildSystemPrompt(
            projectName: projectName,
            projectScenes: projectScenes,
            activeSceneSlug: workspaceVM.selectedSceneSlug,
            sceneDigest: sceneDigest,
            memory: latestMemory,
            requestInlineTitle: isFirstExchange
        )
        let userPrompt = DiagramContextBuilder.buildUserPrompt(text: effectivePrompt, quotes: attachedQuotes)

        // Attach PNG crops (quoted crops first; otherwise full-scene snapshot when image context is enabled).
        var imageAttachments: [AIImageAttachment] = []
        if settings.includeDiagramImage {
            for quote in attachedQuotes.prefix(2) {
                if let cached = quoteCropCache[quote.id] {
                    imageAttachments.append(AIImageAttachment(label: quote.label, data: cached))
                } else if let rel = quote.cropImageRelPath,
                          let loaded = await store.loadQuoteCropPNG(project: project, relativePath: rel) {
                    quoteCropCache[quote.id] = loaded
                    imageAttachments.append(AIImageAttachment(label: quote.label, data: loaded))
                }
            }
            if imageAttachments.isEmpty && !workspaceVM.sceneStore.document.activeElements.isEmpty {
                if let fullPNG = CanvasSnapshotRenderer.renderPNG(
                    document: workspaceVM.sceneStore.document,
                    scale: 1.5,
                    padding: 24.0,
                    maxDimension: 1280.0,
                    darkMode: workspaceVM.effectiveDarkMode
                ) {
                    imageAttachments.append(AIImageAttachment(label: workspaceVM.activeSceneTitle, data: fullPNG))
                }
            }
        }

        let turnID = UUID()
        let effectiveWorkingDir = conversation.summary.linkedWorkingDirectory ?? activeProjectAIDirectoryURL.path
        let request = AITurnRequest(
            turnID: turnID,
            conversationKey: "\(project)::\(conversation.id)",
            resumeSessionID: conversation.summary.linkedProvider == settings.providerKind
                ? conversation.summary.linkedSessionID
                : nil,
            workingDirectory: effectiveWorkingDir,
            systemPrompt: systemPrompt,
            history: priorHistory,
            userPrompt: userPrompt,
            imageAttachments: imageAttachments,
            settings: settings
        )

        isStreaming = true
        streamingText = ""
        streamingThinking = ""
        activeTurnID = turnID

        let currentSettings = settings
        let stream = await orchestrator.streamTurn(request)

        activeStreamTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var accText = ""
            var accThinking = ""
            var capturedExternalSessionID: String? = conversation.summary.linkedSessionID

            do {
                for try await event in stream {
                    switch event {
                    case .sessionInitialized(let sid, _):
                        if currentSettings.providerKind.isCodingAgentCLI && !sid.isEmpty {
                            capturedExternalSessionID = sid
                            if var conv = self.activeConversation, conv.id == conversation.id {
                                conv.summary.linkedProvider = currentSettings.providerKind
                                conv.summary.linkedSessionID = sid
                                if conv.summary.linkedWorkingDirectory == nil {
                                    conv.summary.linkedWorkingDirectory = effectiveWorkingDir
                                }
                                self.activeConversation = conv
                                self.persistConversationQuietly(conv)
                            }
                        }
                    case .thinkingDelta(let delta):
                        accThinking += delta
                        self.streamingThinking = accThinking
                    case .textDelta(let delta):
                        accText += delta
                        self.streamingText = accText
                    case .warning(let note):
                        self.lastDreamStatus = note
                    case .completed:
                        break
                    }
                }

                let parsed = CanvasProposalEngine.parseAssistantResponse(accText)
                let finalContent = parsed.displayText.isEmpty ? "(Empty response)" : parsed.displayText

                if var conv = self.activeConversation, conv.id == conversation.id {
                    if currentSettings.providerKind.isCodingAgentCLI,
                       let sid = capturedExternalSessionID, !sid.isEmpty {
                        conv.summary.linkedProvider = currentSettings.providerKind
                        conv.summary.linkedSessionID = sid
                        if conv.summary.linkedWorkingDirectory == nil {
                            conv.summary.linkedWorkingDirectory = effectiveWorkingDir
                        }
                    }
                    let assistantMsg = AIChatMessage(
                        role: .assistant,
                        content: finalContent,
                        thinking: accThinking.isEmpty ? nil : accThinking,
                        proposals: parsed.proposals,
                        providerKind: currentSettings.providerKind,
                        modelID: currentSettings.resolvedModelID
                    )
                    conv.messages.append(assistantMsg)
                    conv.summary.updatedAt = Date().timeIntervalSince1970
                    conv.summary.messageCount = conv.messages.count

                    if isFirstExchange, !conv.summary.isTitleUserEdited, let autoTitle = parsed.extractedTitle {
                        conv.summary.title = autoTitle
                    }

                    self.activeConversation = conv
                    self.persistConversationQuietly(conv)
                }

                self.isStreaming = false
                self.streamingText = ""
                self.streamingThinking = ""
                self.activeTurnID = nil
                self.activeStreamTask = nil

                // Schedule dirty-gated background dreaming once chat goes idle.
                self.scheduleDirtyDreamIfNeeded(in: workspaceVM, delaySeconds: 90.0)
            } catch {
                self.isStreaming = false
                self.streamingText = ""
                self.streamingThinking = ""
                self.activeTurnID = nil
                self.activeStreamTask = nil

                if let aiErr = error as? AIProviderError, case .cancelled = aiErr {
                    if !accText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       var conv = self.activeConversation, conv.id == conversation.id {
                        let partial = CanvasProposalEngine.parseAssistantResponse(accText)
                        conv.messages.append(AIChatMessage(
                            role: .assistant,
                            content: partial.displayText + "\n\n_(Stopped)_",
                            thinking: accThinking.isEmpty ? nil : accThinking,
                            proposals: partial.proposals,
                            providerKind: currentSettings.providerKind,
                            modelID: currentSettings.resolvedModelID
                        ))
                        conv.summary.updatedAt = Date().timeIntervalSince1970
                        self.activeConversation = conv
                        self.persistConversationQuietly(conv)
                    }
                    return
                }

                let errDesc = error.localizedDescription
                self.errorMessage = errDesc
                if var conv = self.activeConversation, conv.id == conversation.id {
                    conv.messages.append(AIChatMessage(
                        role: .assistant,
                        content: errDesc,
                        providerKind: currentSettings.providerKind,
                        modelID: currentSettings.resolvedModelID,
                        isError: true
                    ))
                    conv.summary.updatedAt = Date().timeIntervalSince1970
                    self.activeConversation = conv
                    self.persistConversationQuietly(conv)
                }
            }
        }
    }

    public func stopStreaming() {
        guard isStreaming else { return }
        let turnID = activeTurnID
        let provider = settings.providerKind
        activeStreamTask?.cancel()
        activeStreamTask = nil
        activeTurnID = nil
        isStreaming = false
        if let turnID {
            let orch = orchestrator
            Task {
                await orch.cancel(turnID: turnID, provider: provider)
            }
        }
    }

    // MARK: - One-Click Proposal Apply / Undo / Highlight

    public func applyProposal(
        messageID: String,
        proposalID: String,
        in workspaceVM: WorkspaceViewModel
    ) {
        guard var conv = activeConversation,
              let mIdx = conv.messages.firstIndex(where: { $0.id == messageID }),
              let pIdx = conv.messages[mIdx].proposals.firstIndex(where: { $0.id == proposalID }) else {
            return
        }

        let proposal = conv.messages[mIdx].proposals[pIdx]
        // Resolve the preceding user message's quotes so `near_quoted` / `replace_quoted` anchor accurately.
        let precedingQuotes: [DiagramQuote] = (mIdx > 0 && conv.messages[mIdx - 1].role == .user)
            ? conv.messages[mIdx - 1].quotes
            : []
        let quotedBounds: CGRect? = precedingQuotes.reduce(nil) { acc, q in
            let r = q.boundingBox.cgRect
            return acc?.union(r) ?? r
        }
        let quotedIDs = Set(precedingQuotes.flatMap(\.elementIDs))

        do {
            let result = try CanvasProposalEngine.applyProposal(
                proposal,
                to: workspaceVM.sceneStore,
                quotedBounds: quotedBounds,
                quotedElementIDs: quotedIDs
            )
            conv.messages[mIdx].proposals[pIdx].status = .applied
            conv.messages[mIdx].proposals[pIdx].appliedAt = Date().timeIntervalSince1970
            conv.summary.updatedAt = Date().timeIntervalSince1970
            activeConversation = conv
            persistConversationQuietly(conv)
            workspaceVM.scheduleDebouncedAutosave()

            let affected = workspaceVM.sceneStore.document.activeElements.filter {
                result.addedElementIDs.contains($0.id) || result.updatedElementIDs.contains($0.id)
            }
            if let bounds = ElementGeometry.sceneBounds(of: affected) {
                pulseHighlight(rect: bounds)
            }
        } catch {
            errorMessage = "Could not apply proposal: \(error.localizedDescription)"
        }
    }

    public func undoAppliedProposal(
        messageID: String,
        proposalID: String,
        in workspaceVM: WorkspaceViewModel
    ) {
        guard workspaceVM.sceneStore.canUndo else { return }
        workspaceVM.sceneStore.undo()
        workspaceVM.scheduleDebouncedAutosave()

        guard var conv = activeConversation,
              let mIdx = conv.messages.firstIndex(where: { $0.id == messageID }),
              let pIdx = conv.messages[mIdx].proposals.firstIndex(where: { $0.id == proposalID }) else {
            return
        }
        conv.messages[mIdx].proposals[pIdx].status = .pending
        conv.messages[mIdx].proposals[pIdx].appliedAt = nil
        activeConversation = conv
        persistConversationQuietly(conv)
    }

    public func dismissProposal(messageID: String, proposalID: String) {
        guard var conv = activeConversation,
              let mIdx = conv.messages.firstIndex(where: { $0.id == messageID }),
              let pIdx = conv.messages[mIdx].proposals.firstIndex(where: { $0.id == proposalID }) else {
            return
        }
        conv.messages[mIdx].proposals[pIdx].status = .dismissed
        activeConversation = conv
        persistConversationQuietly(conv)
    }

    public func highlightProposalTargets(_ proposal: CanvasEditProposal, in workspaceVM: WorkspaceViewModel) {
        let ids = proposal.affectedElementIDs
        let matched = workspaceVM.sceneStore.document.activeElements.filter { ids.contains($0.id) }
        guard !matched.isEmpty, let bounds = ElementGeometry.sceneBounds(of: matched) else { return }
        workspaceVM.sceneStore.selectedElementIDs = Set(matched.map(\.id))
        pulseHighlight(rect: bounds)
    }

    // MARK: - Long-Term Memory ("Dreaming") Controls

    public func runDreamNow(in workspaceVM: WorkspaceViewModel) async {
        guard isEnabled, !isDreaming, let project = workspaceVM.selectedProjectSlug else { return }
        isDreaming = true
        errorMessage = nil
        defer { isDreaming = false }

        let projectName = workspaceVM.currentProject?.name ?? project
        let scenes = workspaceVM.currentProject?.scenes ?? []
        let sceneLoader = makeSceneLoader(project: project, workspaceVM: workspaceVM)

        do {
            let result = try await dreamingEngine.runDreamIfNeeded(
                project: project,
                projectName: projectName,
                scenes: scenes,
                sceneLoader: sceneLoader,
                settings: settings,
                force: true
            )
            memorySnapshot = result.snapshot
            lastDreamStatus = result.digest
        } catch {
            errorMessage = "Dreaming failed: \(error.localizedDescription)"
        }
    }

    public func saveEditedMemory(projectMemory: String, globalMemory: String) async {
        guard let project = activeProjectSlug else { return }
        do {
            let boundedProj = DreamingEngine.boundMarkdown(projectMemory, maxChars: DreamingEngine.maxProjectMemoryChars)
            let boundedGlob = DreamingEngine.boundMarkdown(globalMemory, maxChars: DreamingEngine.maxGlobalMemoryChars)
            try await store.saveProjectMemory(boundedProj, project: project)
            try await store.saveGlobalMemory(boundedGlob)
            memorySnapshot = await store.loadMemorySnapshot(project: project)
            lastDreamStatus = "Saved manual memory edits"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func shutdown() async {
        stopStreaming()
        await dreamingEngine.cancelScheduledDream()
        await orchestrator.shutdownAll()
    }

    // MARK: - Private Helpers

    private func attachQuote(_ quote: inout DiagramQuote, cropPNG: Data?, project: String) {
        if let cropPNG {
            quoteCropCache[quote.id] = cropPNG
            let quoteID = quote.id
            let targetStore = store
            quote.cropImageRelPath = "crops/\(quoteID).png"
            Task {
                _ = try? await targetStore.saveQuoteCropPNG(cropPNG, project: project, quoteID: quoteID)
            }
        }
        pendingQuotes.append(quote)
    }

    private func hydrateCropThumbnails(for conversation: AIConversation) async {
        let project = conversation.summary.projectSlug
        for msg in conversation.messages {
            for quote in msg.quotes {
                guard quoteCropCache[quote.id] == nil, let rel = quote.cropImageRelPath else { continue }
                if let data = await store.loadQuoteCropPNG(project: project, relativePath: rel) {
                    quoteCropCache[quote.id] = data
                }
            }
        }
    }

    private func persistConversationQuietly(_ conversation: AIConversation) {
        let project = conversation.summary.projectSlug
        let targetStore = store
        Task {
            try? await targetStore.saveConversation(conversation)
            let refreshed = await targetStore.listConversations(project: project)
            await MainActor.run {
                if self.activeProjectSlug == project {
                    self.conversations = refreshed
                }
            }
        }
    }

    private func scheduleDirtyDreamIfNeeded(in workspaceVM: WorkspaceViewModel, delaySeconds: TimeInterval) {
        guard isEnabled, settings.dreamMode == .autoOnIdle,
              let project = workspaceVM.selectedProjectSlug else { return }
        let projectName = workspaceVM.currentProject?.name ?? project
        let scenes = workspaceVM.currentProject?.scenes ?? []
        let sceneLoader = makeSceneLoader(project: project, workspaceVM: workspaceVM)
        let currentSettings = settings
        let engine = dreamingEngine

        Task {
            await engine.scheduleIdleDream(
                delaySeconds: delaySeconds,
                project: project,
                projectName: projectName,
                scenes: scenes,
                sceneLoader: sceneLoader,
                settings: currentSettings
            ) { [weak self] result in
                Task { @MainActor [weak self] in
                    guard let self, self.activeProjectSlug == project else { return }
                    self.memorySnapshot = result.snapshot
                    self.lastDreamStatus = "Dreamed: \(result.digest)"
                }
            }
        }
    }

    private func makeSceneLoader(
        project: String,
        workspaceVM: WorkspaceViewModel
    ) -> @Sendable (String) async -> ExcalidrawDocument? {
        { [weak workspaceVM] sceneSlug in
            await Task { @MainActor [weak workspaceVM] in
                guard let vm = workspaceVM else { return nil }
                if vm.selectedProjectSlug == project && vm.selectedSceneSlug == sceneSlug {
                    return vm.sceneStore.document
                }
                return await vm.fetchSceneDocumentForAI(project: project, scene: sceneSlug)
            }.value
        }
    }

    private func persistSettings() {
        if let encoded = try? JSONEncoder().encode(settings) {
            userDefaults.set(encoded, forKey: DefaultsKey.settings)
        }
    }
}
