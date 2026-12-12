import ExcalidrawCore
import ExcalidrawSync
import Foundation

public struct DreamResult: Equatable, Sendable {
    public var didRun: Bool
    public var conversationsProcessed: Int
    public var scenesRefreshed: Int
    public var digest: String
    public var snapshot: AIMemorySnapshot

    public init(
        didRun: Bool,
        conversationsProcessed: Int,
        scenesRefreshed: Int,
        digest: String,
        snapshot: AIMemorySnapshot
    ) {
        self.didRun = didRun
        self.conversationsProcessed = conversationsProcessed
        self.scenesRefreshed = scenesRefreshed
        self.digest = digest
        self.snapshot = snapshot
    }
}

/// Dirty-gated long-term memory ("dreaming") consolidation engine.
///
/// Zero polling timers when idle: checks `dream_state.json` watermarks against conversation
/// timestamps and scene `updatedAt` timestamps, consolidates new architectural decisions,
/// terminology, user style preferences, and open questions into bounded Markdown
/// (`MEMORY.md` + `GLOBAL_MEMORY.md`), and refreshes `scene_summaries.json`.
public actor DreamingEngine {
    public static let maxProjectMemoryChars = 3200
    public static let maxGlobalMemoryChars = 2400

    private let store: AIConversationStore
    private let orchestrator: AIProviderOrchestrator
    private var idleDreamTask: Task<Void, Never>?
    private var isDreaming: Bool = false

    public init(store: AIConversationStore, orchestrator: AIProviderOrchestrator) {
        self.store = store
        self.orchestrator = orchestrator
    }

    public func cancelScheduledDream() {
        idleDreamTask?.cancel()
        idleDreamTask = nil
    }

    /// Returns whether the given project currently has undreamed conversation turns.
    public func hasUndreamedActivity(project: String) async -> Bool {
        let state = await store.loadDreamState()
        let summaries = await store.listConversations(project: project)
        for conv in summaries where conv.messageCount >= 2 {
            let key = Self.watermarkKey(project: project, conversationID: conv.id)
            let lastDreamed = state.dreamedConversationWatermarks[key] ?? 0
            if conv.updatedAt > lastDreamed {
                return true
            }
        }
        return false
    }

    /// Schedules a single one-shot idle dream task (dirty-gated; never spawns recurring timers).
    public func scheduleIdleDream(
        delaySeconds: TimeInterval = 90.0,
        project: String,
        projectName: String,
        scenes: [SceneMeta],
        sceneLoader: @escaping @Sendable (String) async -> ExcalidrawDocument?,
        settings: AIProviderSettings,
        onComplete: (@Sendable (DreamResult) -> Void)? = nil
    ) {
        idleDreamTask?.cancel()
        idleDreamTask = nil
        guard settings.dreamMode == .autoOnIdle else { return }

        let ns = UInt64(max(1.0, delaySeconds) * 1_000_000_000)
        idleDreamTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: ns)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            if let result = try? await self.runDreamIfNeeded(
                project: project,
                projectName: projectName,
                scenes: scenes,
                sceneLoader: sceneLoader,
                settings: settings,
                force: false
            ), result.didRun {
                onComplete?(result)
            }
        }
    }

    /// Runs memory consolidation when undreamed activity exists (or unconditionally when `force == true`).
    public func runDreamIfNeeded(
        project: String,
        projectName: String,
        scenes: [SceneMeta],
        sceneLoader: @escaping @Sendable (String) async -> ExcalidrawDocument?,
        settings: AIProviderSettings,
        force: Bool = false
    ) async throws -> DreamResult {
        idleDreamTask?.cancel()
        idleDreamTask = nil

        guard !isDreaming else {
            let snap = await store.loadMemorySnapshot(project: project)
            return DreamResult(didRun: false, conversationsProcessed: 0, scenesRefreshed: 0, digest: "Dream already in progress", snapshot: snap)
        }
        isDreaming = true
        defer { isDreaming = false }

        var snapshot = await store.loadMemorySnapshot(project: project)
        let summaries = await store.listConversations(project: project)

        // 1. Refresh stale deterministic scene summaries (zero LLM tokens, instant cross-scene awareness).
        var updatedSceneSummaries = snapshot.sceneSummaries
        var refreshedScenes = 0
        for meta in scenes {
            let existing = updatedSceneSummaries[meta.slug]
            if existing == nil || existing!.sceneUpdatedAt != meta.updatedAt {
                if let doc = await sceneLoader(meta.slug) {
                    let digest = DiagramContextBuilder.quickSceneSummary(document: doc, sceneName: meta.name)
                    updatedSceneSummaries[meta.slug] = CachedSceneSummary(
                        sceneSlug: meta.slug,
                        sceneName: meta.name,
                        sceneUpdatedAt: meta.updatedAt,
                        summary: digest,
                        elementCount: doc.activeElements.count
                    )
                    refreshedScenes += 1
                }
            }
        }
        if refreshedScenes > 0 {
            try await store.saveSceneSummaries(updatedSceneSummaries, project: project)
            snapshot.sceneSummaries = updatedSceneSummaries
        }

        // 2. Collect undreamed conversations (supporting both native `agy`-linked sessions and local API chats).
        var undreamedConvs: [AIConversation] = []
        for summary in summaries where summary.messageCount >= 2 || summary.isExternallyLinked {
            let key = Self.watermarkKey(project: project, conversationID: summary.id)
            let lastWatermark = snapshot.dreamState.dreamedConversationWatermarks[key] ?? 0
            if force || summary.updatedAt > lastWatermark {
                if summary.isExternallyLinked,
                   let linkedProvider = summary.linkedProvider,
                   let sid = summary.linkedSessionID {
                    let sidecar = await store.loadSidecar(project: project, id: summary.id)
                    if let replayed = try? await orchestrator.loadExternalSessionHistory(
                        provider: linkedProvider,
                        sessionID: sid,
                        preferredCwd: summary.linkedWorkingDirectory,
                        conversationKey: "\(project)::\(summary.id)",
                        settings: settings,
                        sidecar: sidecar
                    ), replayed.count >= 2 {
                        undreamedConvs.append(AIConversation(summary: summary, messages: replayed))
                    }
                } else if let loaded = try? await store.loadConversation(project: project, id: summary.id),
                          loaded.messages.count >= 2 {
                    undreamedConvs.append(loaded)
                }
            }
        }

        if undreamedConvs.isEmpty && (!force || refreshedScenes == 0) {
            return DreamResult(
                didRun: false,
                conversationsProcessed: 0,
                scenesRefreshed: refreshedScenes,
                digest: refreshedScenes > 0 ? "Refreshed \(refreshedScenes) scene summary(s)" : "Memory already up to date",
                snapshot: snapshot
            )
        }

        // 3. Build consolidation prompt using the fast model tier so dreaming is lightweight & cheap.
        var fastSettings = settings
        if settings.modelID.isEmpty || settings.modelID == settings.providerKind.defaultModelID {
            fastSettings.modelID = settings.providerKind.defaultFastModelID
        }
        fastSettings.reasoningEffort = .low
        fastSettings.includeDiagramImage = false

        let systemPrompt = """
        You are Excalidraw Studio's background memory consolidation ("dreaming") engine.
        Distill durable, high-signal knowledge from recent diagram conversations into two concise Markdown memory files:
        1. `project_memory`: Decisions, architecture invariants, domain glossary/acronyms, component responsibilities, and open questions for project "\(projectName)". Max ~2800 characters.
        2. `global_memory`: Cross-project user preferences (visual style, naming conventions, recurring architectural patterns, diagramming habits). Max ~2000 characters.

        Rules:
        - Merge with existing memory, deduplicate, and REMOVE superseded or contradicted bullets.
        - Skip transient small-talk, typos, and one-off UI glitches.
        - Use crisp Markdown bullet sections (`### Decisions`, `### Architecture`, `### Preferences`, `### Open Questions`).
        - Respond ONLY with a single JSON object (no surrounding prose):
        {
          "project_memory": "markdown string",
          "global_memory": "markdown string",
          "digest": "short 1-line summary like '+2 decisions, ~1 preference updated, -1 stale item'"
        }
        """

        let convExcerpts = undreamedConvs.prefix(6).map { conv -> String in
            let turns = conv.messages.suffix(12).map { msg -> String in
                let who = msg.role == .user ? "User" : "Assistant"
                let quoteNote = msg.quotes.isEmpty ? "" : " [Quoted: \(msg.quotes.map(\.label).joined(separator: ", "))]"
                return "\(who)\(quoteNote): \(String(msg.content.prefix(500)))"
            }.joined(separator: "\n")
            return "### Conversation: \(conv.summary.title)\n\(turns)"
        }.joined(separator: "\n\n")

        let sceneSummaryLines = updatedSceneSummaries.values
            .sorted { $0.sceneName < $1.sceneName }
            .prefix(15)
            .map { "- \($0.sceneName): \($0.summary)" }
            .joined(separator: "\n")

        let userPrompt = """
        ## Existing Global Memory
        \(snapshot.globalMemory.isEmpty ? "(empty)" : snapshot.globalMemory)

        ## Existing Project Memory (\(projectName))
        \(snapshot.projectMemory.isEmpty ? "(empty)" : snapshot.projectMemory)

        ## Project Scene Summaries
        \(sceneSummaryLines.isEmpty ? "(none)" : sceneSummaryLines)

        ## New / Updated Conversations to Consolidate
        \(convExcerpts.isEmpty ? "(none)" : convExcerpts)
        """

        let request = AITurnRequest(
            conversationKey: "dream::\(project)",
            systemPrompt: systemPrompt,
            userPrompt: userPrompt,
            settings: fastSettings,
            timeoutSeconds: 90
        )

        let rawResponse = try await orchestrator.completeText(request)
        let parsed = Self.parseConsolidationResponse(rawResponse)

        let nextProjectMemory = Self.boundMarkdown(
            parsed?.projectMemory ?? snapshot.projectMemory,
            maxChars: Self.maxProjectMemoryChars
        )
        let nextGlobalMemory = Self.boundMarkdown(
            parsed?.globalMemory ?? snapshot.globalMemory,
            maxChars: Self.maxGlobalMemoryChars
        )
        let digest = parsed?.digest ?? "Consolidated \(undreamedConvs.count) conversation(s)"

        try await store.saveProjectMemory(nextProjectMemory, project: project)
        try await store.saveGlobalMemory(nextGlobalMemory)

        var newState = snapshot.dreamState
        let now = Date().timeIntervalSince1970
        newState.lastDreamedAt = now
        for conv in undreamedConvs {
            newState.dreamedConversationWatermarks[Self.watermarkKey(project: project, conversationID: conv.id)] = conv.summary.updatedAt
        }
        newState.log.insert(
            DreamLogEntry(
                projectSlug: project,
                dreamedAt: now,
                conversationsProcessed: undreamedConvs.count,
                scenesRefreshed: refreshedScenes,
                digest: digest
            ),
            at: 0
        )
        try await store.saveDreamState(newState)

        let finalSnapshot = AIMemorySnapshot(
            globalMemory: nextGlobalMemory,
            projectMemory: nextProjectMemory,
            sceneSummaries: updatedSceneSummaries,
            dreamState: newState
        )
        return DreamResult(
            didRun: true,
            conversationsProcessed: undreamedConvs.count,
            scenesRefreshed: refreshedScenes,
            digest: digest,
            snapshot: finalSnapshot
        )
    }

    // MARK: - Pure Parsers (Unit-Testable)

    public struct ParsedDreamPayload: Equatable, Sendable {
        public var projectMemory: String
        public var globalMemory: String
        public var digest: String
    }

    public static func parseConsolidationResponse(_ raw: String) -> ParsedDreamPayload? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate: String
        if let start = trimmed.firstIndex(of: "{"), let end = trimmed.lastIndex(of: "}"), start < end {
            candidate = String(trimmed[start...end])
        } else {
            candidate = trimmed
        }
        guard let data = candidate.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let proj = (obj["project_memory"] as? String ?? obj["projectMemory"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let glob = (obj["global_memory"] as? String ?? obj["globalMemory"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = (obj["digest"] as? String ?? "Memory consolidated")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if proj.isEmpty && glob.isEmpty { return nil }
        return ParsedDreamPayload(projectMemory: proj, globalMemory: glob, digest: digest)
    }

    public static func boundMarkdown(_ text: String, maxChars: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxChars else { return trimmed }
        let prefix = String(trimmed.prefix(maxChars))
        if let lastNewline = prefix.lastIndex(of: "\n") {
            return String(prefix[..<lastNewline]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return prefix
    }

    public static func watermarkKey(project: String, conversationID: String) -> String {
        "\(project)/\(conversationID)"
    }
}
