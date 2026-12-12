import CoreGraphics
import ExcalidrawAI
import ExcalidrawCore
import ExcalidrawRenderer
import ExcalidrawSync
import Foundation
import Testing

private actor MockAIBackend: AIStreamingBackend {
    var callCount: Int = 0
    var lastRequest: AITurnRequest?
    var cannedResponse: String

    init(cannedResponse: String) {
        self.cannedResponse = cannedResponse
    }

    func setResponse(_ text: String) {
        self.cannedResponse = text
    }

    nonisolated func streamTurn(_ request: AITurnRequest) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                await self.record(request)
                let reply = await self.cannedResponse
                continuation.yield(.sessionInitialized(sessionID: "mock-session", model: request.settings.resolvedModelID))
                continuation.yield(.textDelta(reply))
                continuation.yield(.completed(usage: AITokenUsage(inputTokens: 42, outputTokens: 24)))
                continuation.finish()
            }
        }
    }

    private func record(_ request: AITurnRequest) {
        callCount += 1
        lastRequest = request
    }

    func cancel(turnID: UUID) async {}

    func healthCheck(settings: AIProviderSettings, apiKey: String?) async -> AIProviderHealth {
        AIProviderHealth(provider: settings.providerKind, status: .healthy, availableModels: settings.providerKind.suggestedModels)
    }

    func shutdown() async {}
}

@Suite("ExcalidrawAI")
struct ExcalidrawAITests {

    private func makeTempDir(_ prefix: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("ACP JSON-RPC ID preserves exact wire type and model parser splits thought levels")
    func acpProtocolParsingAndPermissionDeny() throws {
        // String ID stays String, Int ID stays Int (required by `agy acp`).
        let strID = try #require(ACPJSONRPCID.fromJSONObject("42"))
        let intID = try #require(ACPJSONRPCID.fromJSONObject(NSNumber(value: 7)))
        #expect(strID == .string("42"))
        #expect(intID == .int(7))
        #expect(ACPJSONRPCID.fromJSONObject(NSNumber(value: true)) == nil)

        let denyStr = AntigravityACPParser.buildPermissionDenyResponse(
            requestID: strID,
            params: ["options": [["kind": "reject_once", "optionId": "deny-1"]]]
        )
        #expect((denyStr["id"] as? String) == "42")
        let resultDict = try #require(denyStr["result"] as? [String: Any])
        let outcome = try #require(resultDict["outcome"] as? [String: Any])
        #expect((outcome["optionId"] as? String) == "deny-1")

        let parsedModel = AntigravityACPParser.parseModelAndThoughtLevel(
            modelID: "gemini-4-neon-xhigh",
            fallbackEffort: .low
        )
        #expect(parsedModel.baseModel == "gemini-4-neon")
        #expect(parsedModel.thoughtLevel == "xhigh")

        let modelsStdout = """
        \r⠋ Fetching available models...\rgemini-4-neon-high             Gemini 4 Neon (High)
        gemini-4-carbon-low            Gemini 4 Carbon (Low)
        claude-sonnet-5-5-medium\tClaude Sonnet 5.5
        """
        let models = AntigravityACPParser.parseAvailableModelsOutput(modelsStdout)
        #expect(models.count == 3)
        #expect(models[0].id == "gemini-4-neon-high")
        #expect(models[0].displayName == "Gemini 4 Neon (High)")
        #expect(models[0].tier == .deep)
        #expect(models[1].id == "gemini-4-carbon-low")
        #expect(models[1].tier == .fast)
        #expect(models[2].id == "claude-sonnet-5-5-medium")
    }

    @Test("Direct API SSE parsers decode Anthropic, OpenAI, and Gemini chunks and build multimodal requests")
    func directAPISSEAndMultimodalRequests() throws {
        let anth = DirectAPISSEParser.parseAnthropicDataLine(#"{"type":"content_block_delta","delta":{"type":"text_delta","text":"Hello"}}"#)
        #expect(anth?.textDelta == "Hello")
        #expect(DirectAPISSEParser.parseAnthropicDataLine(#"{"type":"message_stop"}"#)?.isDone == true)

        let oai = DirectAPISSEParser.parseOpenAIDataLine(#"{"choices":[{"delta":{"content":"World"}}]}"#)
        #expect(oai?.textDelta == "World")
        #expect(DirectAPISSEParser.parseOpenAIDataLine("[DONE]")?.isDone == true)

        let gem = DirectAPISSEParser.parseGeminiDataLine(#"{"candidates":[{"content":{"parts":[{"text":"Plan","thought":true},{"text":"Answer"}]},"finishReason":"STOP"}]}"#)
        #expect(gem?.thinkingDelta == "Plan")
        #expect(gem?.textDelta == "Answer")
        #expect(gem?.isDone == true)

        let settings = AIProviderSettings(providerKind: .anthropicAPI, modelID: "claude-sonnet-4-5")
        let req = AITurnRequest(
            conversationKey: "c1",
            systemPrompt: "sys",
            userPrompt: "describe",
            imageAttachments: [AIImageAttachment(label: "crop", data: Data([0x89, 0x50, 0x4E, 0x47]))],
            settings: settings,
            apiKey: "sk-test-123"
        )
        let urlReq = try DirectAPIProvider.buildURLRequest(for: req)
        #expect(urlReq.value(forHTTPHeaderField: "x-api-key") == "sk-test-123")
        let bodyText = String(decoding: try #require(urlReq.httpBody), as: UTF8.self)
        #expect(bodyText.contains("image"))
        #expect(bodyText.contains("base64"))
    }

    @Test("Conversation store persists multiple conversations, respects user-edited titles, and cleans crops on delete")
    func conversationStoreLifecycle() async throws {
        let root = makeTempDir("excalidraw-ai-store")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AIConversationStore(rootURL: root)

        let c1 = try await store.createConversation(project: "demo", primarySceneSlug: "arch", primarySceneName: "Architecture")
        let c2 = try await store.createConversation(project: "demo", primarySceneSlug: "db", primarySceneName: "Database")

        let relCrop = try await store.saveQuoteCropPNG(Data([0x89, 0x50, 0x4E, 0x47]), project: "demo", quoteID: "q1")
        var loadedC1 = try await store.loadConversation(project: "demo", id: c1.id)
        let quote = DiagramQuote(
            projectSlug: "demo", sceneSlug: "arch", sceneName: "Architecture",
            kind: .selection, elementIDs: ["r1"],
            boundingBox: CodableRect(x: 0, y: 0, width: 100, height: 60),
            label: "API Gateway", summaryText: "- [r1] rectangle", cropImageRelPath: relCrop
        )
        loadedC1.messages.append(AIChatMessage(role: .user, content: "Review gateway", quotes: [quote]))
        try await store.saveConversation(loadedC1)

        // Pin c1 and verify pinned sorts first.
        _ = try await store.togglePinConversation(project: "demo", id: c1.id)
        let list = await store.listConversations(project: "demo")
        #expect(list.count == 2)
        #expect(list.first?.id == c1.id)
        #expect(list.first?.pinned == true)

        // User rename locks out subsequent auto-title overwrite.
        _ = try await store.renameConversation(project: "demo", id: c2.id, newTitle: "My Custom Title", userEdited: true)
        let afterAutoAttempt = try await store.renameConversation(project: "demo", id: c2.id, newTitle: "Auto Title", userEdited: false)
        #expect(afterAutoAttempt?.title == "My Custom Title")

        // Deleting c1 also removes its crop PNG.
        try await store.deleteConversation(project: "demo", id: c1.id)
        #expect(await store.loadQuoteCropPNG(project: "demo", relativePath: relCrop) == nil)
        #expect(await store.listConversations(project: "demo").count == 1)
    }

    @Test("Selection quoting and Circle-to-Quote lasso capture enclosed shapes and cropped PNGs")
    func selectionAndCircleLassoQuoting() throws {
        var doc = ExcalidrawDocument.empty()
        var boxInside = ExcalidrawElement.makeRectangle(id: "api", x: 100, y: 100, width: 140, height: 70)
        let labelInside = ExcalidrawElement.makeText(id: "api-txt", text: "API Gateway", x: 120, y: 120, containerId: "api")
        boxInside.boundElements = [BoundElement(id: "api-txt", type: "text")]

        let boxOutside = ExcalidrawElement.makeRectangle(id: "far", x: 700, y: 700, width: 120, height: 60)
        doc.elements = [boxInside, labelInside, boxOutside]

        // 1. Selection quote automatically expands container + bound text and renders PNG crop.
        let selCapture = try #require(DiagramContextBuilder.makeSelectionQuote(
            document: doc,
            elementIDs: ["api"],
            projectSlug: "p1",
            sceneSlug: "s1",
            sceneName: "Main"
        ))
        #expect(selCapture.quote.elementIDs.contains("api"))
        #expect(selCapture.quote.elementIDs.contains("api-txt"))
        #expect(selCapture.quote.label.contains("API Gateway"))
        #expect((selCapture.cropPNG?.count ?? 0) > 100)

        // 2. Circle-to-Quote polygon captures `api` inside the loop and excludes `far` outside.
        let circleLoop: [CGPoint] = [
            CGPoint(x: 70, y: 70),
            CGPoint(x: 280, y: 70),
            CGPoint(x: 280, y: 210),
            CGPoint(x: 70, y: 210)
        ]
        let lassoCapture = try #require(DiagramContextBuilder.makeLassoQuote(
            document: doc,
            lassoPoints: circleLoop,
            projectSlug: "p1",
            sceneSlug: "s1",
            sceneName: "Main"
        ))
        #expect(lassoCapture.quote.kind == .lassoRegion)
        #expect(lassoCapture.quote.elementIDs.contains("api"))
        #expect(!lassoCapture.quote.elementIDs.contains("far"))
        #expect((lassoCapture.cropPNG?.count ?? 0) > 100)

        // 3. Inline auto-title extraction strips tag cleanly.
        let (clean, title) = DiagramContextBuilder.extractInlineTitle(from: "Here is the analysis.\n\n<chat_title>API Gateway Caching Plan</chat_title>")
        #expect(clean == "Here is the analysis.")
        #expect(title == "API Gateway Caching Plan")
    }

    @Test("Canvas edit proposals parse cleanly and apply in a single atomic Undo step")
    @MainActor
    func proposalParsingAndAtomicUndo() throws {
        var doc = ExcalidrawDocument.empty()
        var existing = ExcalidrawElement.makeRectangle(id: "svc-1", x: 40, y: 40, width: 160, height: 70)
        let label = ExcalidrawElement.makeText(id: "svc-1-txt", text: "Old Service", x: 60, y: 60, containerId: "svc-1")
        existing.boundElements = [BoundElement(id: "svc-1-txt", type: "text")]
        let obsolete = ExcalidrawElement.makeRectangle(id: "old-box", x: 40, y: 200, width: 100, height: 50)
        doc.elements = [existing, label, obsolete]

        let store = SceneStore(document: doc)
        let preElementCount = store.document.activeElements.count

        let assistantOutput = """
        I suggest renaming the service, adding a Redis cache connected from it, and removing the obsolete box.

        ```excalidraw-proposal
        {
          "title": "Add Redis Cache & Rename",
          "summary": "Updates Old Service, adds Redis box, removes old-box",
          "operations": [
            { "op": "update_elements", "elementIDs": ["svc-1"], "text": "Auth Gateway", "strokeColor": "#1971c2" },
            { "op": "add_element", "type": "rectangle", "text": "Redis Cache", "backgroundColor": "#fff9db" },
            { "op": "delete_elements", "elementIDs": ["old-box"] }
          ]
        }
        ```

        <chat_title>Auth Gateway Redis Refactor</chat_title>
        """

        let parsed = CanvasProposalEngine.parseAssistantResponse(assistantOutput)
        #expect(parsed.extractedTitle == "Auth Gateway Redis Refactor")
        #expect(!parsed.displayText.contains("excalidraw-proposal"))
        #expect(parsed.proposals.count == 1)

        let proposal = try #require(parsed.proposals.first)
        let applyRes = try CanvasProposalEngine.applyProposal(proposal, to: store)
        #expect(applyRes.updatedElementIDs.contains("svc-1"))
        #expect(!applyRes.addedElementIDs.isEmpty)
        #expect(applyRes.deletedElementIDs.contains("old-box"))
        #expect(store.document.element(withID: "svc-1-txt")?.text == "Auth Gateway")
        #expect(store.document.element(withID: "old-box")?.isDeleted == true)

        // Single Undo step restores the ENTIRE document before the proposal!
        #expect(store.canUndo)
        store.undo()
        #expect(store.document.activeElements.count == preElementCount)
        #expect(store.document.element(withID: "svc-1-txt")?.text == "Old Service")
        #expect(store.document.element(withID: "old-box")?.isDeleted == false)
    }

    @Test("Dreaming engine consolidates undreamed conversations into MEMORY.md and is a no-op when clean")
    func dirtyGatedDreamingConsolidation() async throws {
        let root = makeTempDir("excalidraw-ai-dream")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = AIConversationStore(rootURL: root)
        let mockBackend = MockAIBackend(cannedResponse: """
        {
          "project_memory": "### Decisions\\n- Use Redis for session tokens\\n- Keep API Gateway stateless",
          "global_memory": "### Preferences\\n- Prefers Architect roughness=0 for system architecture diagrams",
          "digest": "+2 decisions, +1 preference"
        }
        """)
        let orchestrator = AIProviderOrchestrator(
            agyProvider: mockBackend,
            directAPIProvider: mockBackend,
            secretStore: InMemorySecretStore()
        )
        let engine = DreamingEngine(store: store, orchestrator: orchestrator)

        // Create a 2-turn conversation so there is undreamed activity.
        var conv = try await store.createConversation(project: "arch-proj", primarySceneSlug: "main", primarySceneName: "Main")
        conv.messages = [
            AIChatMessage(role: .user, content: "Let's use Redis for session tokens and Architect roughness=0"),
            AIChatMessage(role: .assistant, content: "Sounds great—stateless API Gateway backed by Redis.")
        ]
        conv.summary.updatedAt = Date().timeIntervalSince1970
        try await store.saveConversation(conv)

        #expect(await engine.hasUndreamedActivity(project: "arch-proj") == true)

        let scenes = [SceneMeta(slug: "main", name: "Main", updatedAt: 100)]
        let sampleDoc = ExcalidrawDocument.empty()
        let firstRun = try await engine.runDreamIfNeeded(
            project: "arch-proj",
            projectName: "Architecture Project",
            scenes: scenes,
            sceneLoader: { _ in sampleDoc },
            settings: AIProviderSettings(providerKind: .antigravityACP),
            force: false
        )

        #expect(firstRun.didRun == true)
        #expect(firstRun.conversationsProcessed == 1)
        #expect(firstRun.scenesRefreshed == 1)
        #expect(firstRun.snapshot.projectMemory.contains("Redis for session tokens"))
        #expect(firstRun.snapshot.globalMemory.contains("Architect roughness=0"))
        #expect(await mockBackend.callCount == 1)

        // Second non-forced run with zero new messages must be a 100% no-op (zero LLM calls).
        #expect(await engine.hasUndreamedActivity(project: "arch-proj") == false)
        let secondRun = try await engine.runDreamIfNeeded(
            project: "arch-proj",
            projectName: "Architecture Project",
            scenes: scenes,
            sceneLoader: { _ in sampleDoc },
            settings: AIProviderSettings(providerKind: .antigravityACP),
            force: false
        )
        #expect(secondRun.didRun == false)
        #expect(await mockBackend.callCount == 1)
    }

    @Test("agy-linked conversations store zero duplicate message JSON and replay cleanly with sidecar quotes")
    func agyLinkedSessionNoDuplicateHistoryAndReplay() async throws {
        let root = makeTempDir("excalidraw-ai-agy-link")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AIConversationStore(rootURL: root)

        // 1. Parse ACP `session/list` payload.
        let listResult: [String: Any] = [
            "sessions": [
                ["sessionId": "sess-old", "title": "Older Thread", "updatedAt": "2026-12-01T10:00:00Z"],
                ["sessionId": "sess-new", "title": "Architecture Review", "cwd": "/tmp/ws", "updatedAt": "2026-12-08T18:30:00Z"]
            ]
        ]
        let parsedSessions = AntigravityACPParser.parseSessionListResult(listResult)
        #expect(parsedSessions.count == 2)
        #expect(parsedSessions[0].sessionID == "sess-new")

        // 2. Link external session and save messages with a diagram quote + applied proposal.
        let linkedSummary = try await store.linkExternalSession(
            project: "demo",
            external: parsedSessions[0],
            primarySceneSlug: "main",
            primarySceneName: "Main"
        )
        #expect(linkedSummary.isExternallyLinked)
        #expect(linkedSummary.resumeCLICommand == "agy -r sess-new")

        let quote = DiagramQuote(
            projectSlug: "demo", sceneSlug: "main", sceneName: "Main",
            kind: .lassoRegion, elementIDs: ["r1"],
            boundingBox: CodableRect(x: 10, y: 20, width: 100, height: 80),
            label: "Auth Service", summaryText: "- [r1] rectangle"
        )
        let proposal = CanvasEditProposal(
            title: "Add Redis Cache",
            summary: "Adds Redis node",
            operations: [.addElement(AddElementSpec(type: "rectangle", text: "Redis"))],
            status: .applied
        )
        let conv = AIConversation(
            summary: linkedSummary,
            messages: [
                AIChatMessage(role: .user, content: "Should we add a cache?", quotes: [quote]),
                AIChatMessage(role: .assistant, content: "Yes, add Redis.", proposals: [proposal])
            ]
        )
        try await store.saveConversation(conv)

        // Verify ZERO `<conv-id>.json` message transcript file exists on disk!
        let transcriptURL = store.conversationFileURL(project: "demo", conversationID: linkedSummary.id)
        let sidecarURL = store.conversationSidecarURL(project: "demo", conversationID: linkedSummary.id)
        #expect(!FileManager.default.fileExists(atPath: transcriptURL.path))
        #expect(FileManager.default.fileExists(atPath: sidecarURL.path))

        // 3. Replaying ACP `session/load` chunks restores clean user/assistant turns + sidecar quotes + Applied status.
        let loadedSidecar = await store.loadSidecar(project: "demo", id: linkedSummary.id)
        let replayed = AntigravityACPParser.buildMessagesFromReplayedChunks(
            [
                ("user_message_chunk", "## Quoted Diagram Context\n[Quote 1]\n\n## User Message\nShould we add a cache?"),
                ("agent_thought_chunk", "Considering latency..."),
                ("agent_message_chunk", """
                Yes, add Redis.

                ```excalidraw-proposal
                {
                  "title": "Add Redis Cache",
                  "summary": "Adds Redis node",
                  "operations": [{ "op": "add_element", "type": "rectangle", "text": "Redis" }]
                }
                ```
                """)
            ],
            sidecar: loadedSidecar,
            modelID: "gemini-4-carbon"
        )

        #expect(replayed.count == 2)
        #expect(replayed[0].role == .user)
        #expect(replayed[0].content == "Should we add a cache?")
        #expect(replayed[0].quotes.first?.label == "Auth Service")
        #expect(replayed[1].role == .assistant)
        #expect(replayed[1].thinking == "Considering latency...")
        #expect(replayed[1].proposals.first?.status == .applied)

        // Rename & pin work cleanly on index-only externally linked sessions.
        let renamed = try await store.renameConversation(project: "demo", id: linkedSummary.id, newTitle: "Redis Cache Thread", userEdited: true)
        #expect(renamed?.title == "Redis Cache Thread")
        let pinned = try await store.togglePinConversation(project: "demo", id: linkedSummary.id)
        #expect(pinned.pinned == true)
    }

    @Test("Claude Code native JSONL session discovery, parsing, stdin envelope, and zero-duplicate linking")
    func claudeCodeNativeSessionLinking() async throws {
        let claudeRoot = makeTempDir("excalidraw-claude-projects")
        let storeRoot = makeTempDir("excalidraw-claude-store")
        defer {
            try? FileManager.default.removeItem(at: claudeRoot)
            try? FileManager.default.removeItem(at: storeRoot)
        }

        let cwd = "/Users/autumn/Documents/ExcalidrawStudio/projects/demo/ai"
        let encoded = ClaudeCodeParser.encodeProjectDirectoryName(cwd)
        #expect(encoded == "-Users-autumn-Documents-ExcalidrawStudio-projects-demo-ai")

        let projDir = claudeRoot.appendingPathComponent(encoded, isDirectory: true)
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)
        let sessionID = "11111111-2222-3333-4444-555555555555"
        let jsonl = """
        {"type":"user","uuid":"u1","cwd":"\(cwd)","sessionId":"\(sessionID)","timestamp":"2026-12-09T10:00:00Z","message":{"role":"user","content":"## Quoted Diagram Context\\n[Quote 1]\\n\\n## User Message\\nReview the payment gateway"}}
        {"type":"user","uuid":"u-meta","isMeta":true,"message":{"role":"user","content":"ignored meta"}}
        {"type":"assistant","uuid":"a1","timestamp":"2026-12-09T10:00:05Z","message":{"role":"assistant","model":"claude-sonnet-4-5","content":[{"type":"thinking","thinking":"Checking retry semantics..."},{"type":"text","text":"Add an idempotency key store.\\n\\n```excalidraw-proposal\\n{\\n  \\"title\\": \\"Add Idempotency Store\\",\\n  \\"summary\\": \\"Adds DB node\\",\\n  \\"operations\\": [{\\"op\\": \\"add_element\\", \\"type\\": \\"rectangle\\", \\"text\\": \\"Idempotency DB\\"}]\\n}\\n```"}]}}
        """
        try jsonl.write(to: projDir.appendingPathComponent("\(sessionID).jsonl"), atomically: true, encoding: .utf8)

        // 1. Scan sessions directly from disk (zero CLI spawn).
        let provider = ClaudeCodeProvider(projectsRootURL: claudeRoot)
        let sessions = await provider.listSessions()
        #expect(sessions.count == 1)
        #expect(sessions[0].sessionID == sessionID)
        #expect(sessions[0].title == "Review the payment gateway")
        #expect(sessions[0].cwd == cwd)

        // 2. Link in AIConversationStore -> verify resume command & zero `<conv-id>.json` transcript.
        let convStore = AIConversationStore(rootURL: storeRoot)
        let summary = try await convStore.linkExternalSession(project: "demo", external: sessions[0])
        #expect(summary.isExternallyLinked)
        #expect(summary.resumeCLICommand == "claude --resume \(sessionID)")
        #expect(summary.linkedWorkingDirectory == cwd)

        let sidecar = AIConversationSidecar(
            proposalStatusesByAssistantTurn: [0: ["Add Idempotency Store": .applied]]
        )
        let replayed = try await provider.loadSessionHistory(sessionID: sessionID, preferredCwd: cwd, sidecar: sidecar)
        #expect(replayed.count == 2)
        #expect(replayed[0].content == "Review the payment gateway")
        #expect(replayed[1].thinking == "Checking retry semantics...")
        #expect(replayed[1].proposals.first?.status == .applied)

        // Verify multimodal stdin envelope structure.
        let envelopeData = try ClaudeCodeParser.buildStdinEnvelope(
            text: "Inspect this crop",
            imageAttachments: [AIImageAttachment(label: "crop", data: Data([0x89, 0x50]))]
        )
        let envelopeText = String(decoding: envelopeData, as: UTF8.self)
        #expect(envelopeText.contains(#""type":"user""#))
        #expect(envelopeText.contains(#""media_type":"image/png""#))
    }

    @Test("Codex CLI exec JSONL streaming, rollout session discovery, and native history replay")
    func codexCLINativeSessionLinking() async throws {
        let codexHome = makeTempDir("excalidraw-codex-home")
        let storeRoot = makeTempDir("excalidraw-codex-store")
        defer {
            try? FileManager.default.removeItem(at: codexHome)
            try? FileManager.default.removeItem(at: storeRoot)
        }

        // 1. Verify `codex exec --json` stream event parsing.
        let started = CodexCLIParser.parseExecJSONLine(#"{"type":"thread.started","thread_id":"thr_abc123"}"#)
        #expect(started?.threadID == "thr_abc123")
        let delta = CodexCLIParser.parseExecJSONLine(#"{"type":"item/agentMessage/delta","delta":"Hello "}"#)
        #expect(delta?.textDelta == "Hello ")
        let completed = CodexCLIParser.parseExecJSONLine(#"{"type":"item.completed","item":{"type":"agentMessage","text":"Full reply"}}"#)
        #expect(completed?.completedItemText == "Full reply")
        let done = CodexCLIParser.parseExecJSONLine(#"{"type":"turn.completed","usage":{"input_tokens":100,"output_tokens":50}}"#)
        #expect(done?.isTurnComplete == true)
        #expect(done?.usage?.outputTokens == 50)

        // 2. Create mock `$CODEX_HOME/sessions/2026/12/09/rollout-...-<uuid>.jsonl` + `session_index.jsonl`.
        let sessionID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        let dayDir = codexHome.appendingPathComponent("sessions/2026/12/09", isDirectory: true)
        try FileManager.default.createDirectory(at: dayDir, withIntermediateDirectories: true)

        let indexLine = #"{"id":"\#(sessionID)","thread_name":"Diagram Queue Topology"}"#
        try indexLine.write(to: codexHome.appendingPathComponent("session_index.jsonl"), atomically: true, encoding: .utf8)

        let rolloutJSONL = """
        {"timestamp":"2026-12-09T11:00:00Z","type":"session_meta","payload":{"id":"\(sessionID)","cwd":"/tmp/demo"}}
        {"timestamp":"2026-12-09T11:00:01Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"## System & Diagram Context\\n...\\n\\n## User Message\\nAdd a dead letter queue"}]}}
        {"timestamp":"2026-12-09T11:00:04Z","type":"response_item","payload":{"type":"reasoning","summary":[{"type":"summary_text","text":"Evaluating retry storms"}]}}
        {"timestamp":"2026-12-09T11:00:05Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Adding a DLQ consumer off the retry topic."}]}}
        """
        try rolloutJSONL.write(
            to: dayDir.appendingPathComponent("rollout-2026-12-09T11-00-00-\(sessionID).jsonl"),
            atomically: true,
            encoding: .utf8
        )

        let provider = CodexCLIProvider(codexHomeURL: codexHome)
        let sessions = await provider.listSessions()
        #expect(sessions.count == 1)
        #expect(sessions[0].sessionID == sessionID)
        #expect(sessions[0].title == "Diagram Queue Topology")

        let convStore = AIConversationStore(rootURL: storeRoot)
        let summary = try await convStore.linkExternalSession(project: "demo", external: sessions[0])
        #expect(summary.isExternallyLinked)
        #expect(summary.resumeCLICommand == "codex resume \(sessionID)")

        let replayed = try await provider.loadSessionHistory(sessionID: sessionID)
        #expect(replayed.count == 2)
        #expect(replayed[0].content == "Add a dead letter queue")
        #expect(replayed[1].thinking == "Evaluating retry storms")
        #expect(replayed[1].content == "Adding a DLQ consumer off the retry topic.")
    }
}
