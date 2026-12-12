import Foundation

/// Unified router dispatching streaming chat, native coding-agent session linking (`agy`, `claude`, `codex`),
/// and background memory consolidation turns to either local coding-agent CLIs or `DirectAPIProvider`.
public actor AIProviderOrchestrator {
    private let agyProvider: any AIStreamingBackend
    private let claudeProvider: any AIStreamingBackend
    private let codexProvider: any AIStreamingBackend
    private let directAPIProvider: any AIStreamingBackend
    private let secretStore: any AISecretStore

    public init(
        agyProvider: any AIStreamingBackend = AntigravityACPProvider(),
        claudeProvider: any AIStreamingBackend = ClaudeCodeProvider(),
        codexProvider: any AIStreamingBackend = CodexCLIProvider(),
        directAPIProvider: any AIStreamingBackend = DirectAPIProvider(),
        secretStore: any AISecretStore = KeychainSecretStore()
    ) {
        self.agyProvider = agyProvider
        self.claudeProvider = claudeProvider
        self.codexProvider = codexProvider
        self.directAPIProvider = directAPIProvider
        self.secretStore = secretStore
    }

    public static func secretAccountKey(for kind: AIProviderKind) -> String {
        "api_key.\(kind.rawValue)"
    }

    public func loadAPIKey(for kind: AIProviderKind) -> String? {
        guard kind.requiresAPIKey else { return nil }
        return secretStore.loadSecret(for: Self.secretAccountKey(for: kind))
    }

    public func saveAPIKey(_ key: String, for kind: AIProviderKind) throws {
        guard kind.requiresAPIKey else { return }
        try secretStore.saveSecret(key, for: Self.secretAccountKey(for: kind))
    }

    public func hasAPIKey(for kind: AIProviderKind) -> Bool {
        guard let key = loadAPIKey(for: kind) else { return false }
        return !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func healthCheck(settings: AIProviderSettings) async -> AIProviderHealth {
        let key = loadAPIKey(for: settings.providerKind)
        let backend = backend(for: settings.providerKind)
        return await backend.healthCheck(settings: settings, apiKey: key)
    }

    public func streamTurn(_ request: AITurnRequest) -> AsyncThrowingStream<AIStreamEvent, Error> {
        var resolved = request
        if resolved.apiKey == nil {
            resolved.apiKey = loadAPIKey(for: request.settings.providerKind)
        }
        let target = backend(for: resolved.settings.providerKind)
        return target.streamTurn(resolved)
    }

    /// Runs a non-streaming turn and returns the full concatenated assistant response text.
    public func completeText(_ request: AITurnRequest) async throws -> String {
        var output = ""
        for try await event in streamTurn(request) {
            if case .textDelta(let delta) = event {
                output += delta
            }
        }
        return output
    }

    public func cancel(turnID: UUID, provider: AIProviderKind) async {
        await backend(for: provider).cancel(turnID: turnID)
    }

    public func shutdownAll() async {
        await agyProvider.shutdown()
        await claudeProvider.shutdown()
        await codexProvider.shutdown()
        await directAPIProvider.shutdown()
    }

    /// Lists native sessions owned by the selected coding agent (`agy`, `claude`, or `codex`).
    public func listExternalSessions(settings: AIProviderSettings) async throws -> [ExternalSessionSummary] {
        switch settings.providerKind {
        case .antigravityACP:
            guard let acp = agyProvider as? AntigravityACPProvider else { return [] }
            return try await acp.listSessions(settings: settings)
        case .claudeCodeCLI:
            guard let claude = claudeProvider as? ClaudeCodeProvider else { return [] }
            return await claude.listSessions()
        case .codexCLI:
            guard let codex = codexProvider as? CodexCLIProvider else { return [] }
            return await codex.listSessions()
        case .anthropicAPI, .openAICompatibleAPI, .geminiAPI:
            return []
        }
    }

    /// Loads & replays history directly from `agy` ACP (`session/load`), Claude Code (`~/.claude/projects/.../*.jsonl`),
    /// or Codex (`~/.codex/sessions/.../*.jsonl`) without storing duplicate transcripts.
    public func loadExternalSessionHistory(
        provider: AIProviderKind,
        sessionID: String,
        preferredCwd: String? = nil,
        conversationKey: String,
        settings: AIProviderSettings,
        sidecar: AIConversationSidecar = AIConversationSidecar()
    ) async throws -> [AIChatMessage] {
        switch provider {
        case .antigravityACP:
            guard let acp = agyProvider as? AntigravityACPProvider else { return [] }
            return try await acp.loadSessionHistory(
                sessionID: sessionID,
                conversationKey: conversationKey,
                settings: settings,
                sidecar: sidecar
            )
        case .claudeCodeCLI:
            guard let claude = claudeProvider as? ClaudeCodeProvider else { return [] }
            return try await claude.loadSessionHistory(
                sessionID: sessionID,
                preferredCwd: preferredCwd,
                sidecar: sidecar
            )
        case .codexCLI:
            guard let codex = codexProvider as? CodexCLIProvider else { return [] }
            return try await codex.loadSessionHistory(
                sessionID: sessionID,
                sidecar: sidecar
            )
        case .anthropicAPI, .openAICompatibleAPI, .geminiAPI:
            return []
        }
    }

    private func backend(for kind: AIProviderKind) -> any AIStreamingBackend {
        switch kind {
        case .antigravityACP:
            return agyProvider
        case .claudeCodeCLI:
            return claudeProvider
        case .codexCLI:
            return codexProvider
        case .anthropicAPI, .openAICompatibleAPI, .geminiAPI:
            return directAPIProvider
        }
    }
}
