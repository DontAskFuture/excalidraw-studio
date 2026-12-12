import CoreGraphics
import ExcalidrawCore
import ExcalidrawSync
import Foundation

// MARK: - Provider & Settings Types

public enum AIProviderKind: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case antigravityACP = "antigravity_acp"
    case claudeCodeCLI = "claude_code_cli"
    case codexCLI = "codex_cli"
    case anthropicAPI = "anthropic_api"
    case openAICompatibleAPI = "openai_compatible_api"
    case geminiAPI = "gemini_api"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .antigravityACP: return "Antigravity CLI (agy)"
        case .claudeCodeCLI: return "Claude Code CLI (claude)"
        case .codexCLI: return "Codex CLI (codex)"
        case .anthropicAPI: return "Anthropic API Key"
        case .openAICompatibleAPI: return "OpenAI / Compatible API"
        case .geminiAPI: return "Google Gemini API"
        }
    }

    public var shortBadgeName: String {
        switch self {
        case .antigravityACP: return "agy"
        case .claudeCodeCLI: return "claude"
        case .codexCLI: return "codex"
        case .anthropicAPI: return "Anthropic"
        case .openAICompatibleAPI: return "OpenAI"
        case .geminiAPI: return "Gemini"
        }
    }

    public var isCodingAgentCLI: Bool {
        switch self {
        case .antigravityACP, .claudeCodeCLI, .codexCLI:
            return true
        case .anthropicAPI, .openAICompatibleAPI, .geminiAPI:
            return false
        }
    }

    public var requiresAPIKey: Bool {
        !isCodingAgentCLI
    }

    public var defaultBaseURL: String {
        switch self {
        case .antigravityACP, .claudeCodeCLI, .codexCLI: return ""
        case .anthropicAPI: return "https://api.anthropic.com"
        case .openAICompatibleAPI: return "https://api.openai.com/v1"
        case .geminiAPI: return "https://generativelanguage.googleapis.com"
        }
    }

    public var defaultModelID: String {
        switch self {
        case .antigravityACP: return "gemini-4-carbon-medium"
        case .claudeCodeCLI: return "sonnet"
        case .codexCLI: return "gpt-5.3-codex"
        case .anthropicAPI: return "claude-sonnet-4-5"
        case .openAICompatibleAPI: return "gpt-4.1"
        case .geminiAPI: return "gemini-2.5-flash"
        }
    }

    public var defaultFastModelID: String {
        switch self {
        case .antigravityACP: return "gemini-4-carbon-low"
        case .claudeCodeCLI: return "haiku"
        case .codexCLI: return "gpt-5.1-codex-mini"
        case .anthropicAPI: return "claude-haiku-4-5"
        case .openAICompatibleAPI: return "gpt-4.1-mini"
        case .geminiAPI: return "gemini-2.5-flash"
        }
    }

    public var suggestedModels: [AIModelDescriptor] {
        switch self {
        case .antigravityACP:
            return [
                AIModelDescriptor(id: "gemini-4-carbon-low", displayName: "Gemini 4 Carbon (Low)", tier: .fast),
                AIModelDescriptor(id: "gemini-4-carbon-medium", displayName: "Gemini 4 Carbon (Medium)", tier: .balanced),
                AIModelDescriptor(id: "gemini-4-neon-high", displayName: "Gemini 4 Neon (High)", tier: .deep),
                AIModelDescriptor(id: "claude-sonnet-5-5-medium", displayName: "Claude Sonnet 5.5 (Medium)", tier: .balanced),
                AIModelDescriptor(id: "claude-opus-5-5-high", displayName: "Claude Opus 5.5 (High)", tier: .deep)
            ]
        case .claudeCodeCLI:
            return [
                AIModelDescriptor(id: "sonnet", displayName: "Claude Sonnet", tier: .balanced),
                AIModelDescriptor(id: "opus", displayName: "Claude Opus", tier: .deep),
                AIModelDescriptor(id: "haiku", displayName: "Claude Haiku", tier: .fast)
            ]
        case .codexCLI:
            return [
                AIModelDescriptor(id: "gpt-5.3-codex", displayName: "GPT-5.3 Codex", tier: .balanced),
                AIModelDescriptor(id: "gpt-5.4", displayName: "GPT-5.4", tier: .deep),
                AIModelDescriptor(id: "gpt-5.1-codex-mini", displayName: "GPT-5.1 Codex Mini", tier: .fast),
                AIModelDescriptor(id: "o4-mini", displayName: "o4-mini", tier: .fast)
            ]
        case .anthropicAPI:
            return [
                AIModelDescriptor(id: "claude-sonnet-4-5", displayName: "Claude Sonnet 4.5", tier: .balanced),
                AIModelDescriptor(id: "claude-opus-4-5", displayName: "Claude Opus 4.5", tier: .deep),
                AIModelDescriptor(id: "claude-haiku-4-5", displayName: "Claude Haiku 4.5", tier: .fast)
            ]
        case .openAICompatibleAPI:
            return [
                AIModelDescriptor(id: "gpt-4.1", displayName: "GPT-4.1", tier: .balanced),
                AIModelDescriptor(id: "gpt-4.1-mini", displayName: "GPT-4.1 Mini", tier: .fast),
                AIModelDescriptor(id: "o4-mini", displayName: "o4-mini", tier: .deep)
            ]
        case .geminiAPI:
            return [
                AIModelDescriptor(id: "gemini-2.5-flash", displayName: "Gemini 2.5 Flash", tier: .fast),
                AIModelDescriptor(id: "gemini-2.5-pro", displayName: "Gemini 2.5 Pro", tier: .deep)
            ]
        }
    }

    public static var availableOnCurrentPlatform: [AIProviderKind] {
        #if os(macOS)
        return Self.allCases
        #else
        return [.anthropicAPI, .openAICompatibleAPI, .geminiAPI]
        #endif
    }
}

public enum AIReasoningEffort: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case low
    case medium
    case high
    case xhigh

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        case .xhigh: return "Max"
        }
    }
}

public enum AIDreamMode: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case autoOnIdle = "auto_on_idle"
    case manualOnly = "manual_only"
    case off = "off"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .autoOnIdle: return "Auto on Idle (Recommended)"
        case .manualOnly: return "Manual Only"
        case .off: return "Off"
        }
    }
}

public enum AIModelTier: String, Codable, Hashable, Sendable {
    case fast
    case balanced
    case deep
}

public struct AIModelDescriptor: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: String
    public var displayName: String
    public var tier: AIModelTier

    public init(id: String, displayName: String, tier: AIModelTier = .balanced) {
        self.id = id
        self.displayName = displayName
        self.tier = tier
    }
}

public struct AIProviderSettings: Codable, Equatable, Hashable, Sendable {
    public var providerKind: AIProviderKind
    public var modelID: String
    public var reasoningEffort: AIReasoningEffort
    public var apiBaseURL: String
    public var includeDiagramImage: Bool
    public var dreamMode: AIDreamMode
    public var customBinaryPath: String

    public init(
        providerKind: AIProviderKind = AIProviderSettings.defaultProviderKind,
        modelID: String = "",
        reasoningEffort: AIReasoningEffort = .medium,
        apiBaseURL: String = "",
        includeDiagramImage: Bool = true,
        dreamMode: AIDreamMode = .autoOnIdle,
        customBinaryPath: String = ""
    ) {
        self.providerKind = providerKind
        self.modelID = modelID.isEmpty ? providerKind.defaultModelID : modelID
        self.reasoningEffort = reasoningEffort
        self.apiBaseURL = apiBaseURL.isEmpty ? providerKind.defaultBaseURL : apiBaseURL
        self.includeDiagramImage = includeDiagramImage
        self.dreamMode = dreamMode
        self.customBinaryPath = customBinaryPath
    }

    public static var defaultProviderKind: AIProviderKind {
        #if os(macOS)
        return .antigravityACP
        #else
        return .anthropicAPI
        #endif
    }

    public var resolvedModelID: String {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? providerKind.defaultModelID : trimmed
    }

    public var resolvedBaseURL: String {
        let trimmed = apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? providerKind.defaultBaseURL : trimmed
    }
}

public enum AIProviderHealthStatus: String, Codable, Equatable, Sendable {
    case healthy
    case unauthenticated
    case unconfigured
    case unavailable
}

public struct AIProviderHealth: Equatable, Sendable {
    public var provider: AIProviderKind
    public var status: AIProviderHealthStatus
    public var binaryPath: String?
    public var availableModels: [AIModelDescriptor]
    public var diagnosticMessage: String?

    public init(
        provider: AIProviderKind,
        status: AIProviderHealthStatus,
        binaryPath: String? = nil,
        availableModels: [AIModelDescriptor] = [],
        diagnosticMessage: String? = nil
    ) {
        self.provider = provider
        self.status = status
        self.binaryPath = binaryPath
        self.availableModels = availableModels
        self.diagnosticMessage = diagnosticMessage
    }
}

// MARK: - Streaming & Errors

public struct AITokenUsage: Codable, Equatable, Hashable, Sendable {
    public var inputTokens: Int
    public var outputTokens: Int

    public init(inputTokens: Int = 0, outputTokens: Int = 0) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }
}

public enum AIStreamEvent: Sendable {
    case sessionInitialized(sessionID: String, model: String)
    case thinkingDelta(String)
    case textDelta(String)
    case warning(String)
    case completed(usage: AITokenUsage?)
}

public enum AIProviderError: Error, LocalizedError, Sendable {
    case missingAPIKey(AIProviderKind)
    case binaryNotFound(String)
    case invalidEndpoint(String)
    case httpError(statusCode: Int, message: String)
    case protocolError(String)
    case timeout(TimeInterval)
    case cancelled
    case unsupportedOnPlatform(AIProviderKind)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey(let kind):
            return "No API key saved for \(kind.displayName). Add one in Settings → AI Assistant."
        case .binaryNotFound(let name):
            return "Could not find '\(name)' on PATH (checked ~/.local/bin, /opt/homebrew/bin, /usr/local/bin)."
        case .invalidEndpoint(let url):
            return "Invalid API endpoint URL: \(url)"
        case .httpError(let statusCode, let message):
            return "Provider HTTP \(statusCode): \(message)"
        case .protocolError(let message):
            return "AI provider error: \(message)"
        case .timeout(let seconds):
            return "AI request timed out after \(Int(seconds))s."
        case .cancelled:
            return "Generation stopped."
        case .unsupportedOnPlatform(let kind):
            return "\(kind.displayName) is only available on macOS."
        }
    }
}

public struct AIImageAttachment: Equatable, Sendable {
    public var label: String
    public var mimeType: String
    public var data: Data

    public init(label: String, mimeType: String = "image/png", data: Data) {
        self.label = label
        self.mimeType = mimeType
        self.data = data
    }
}

public struct AIHistoryMessage: Equatable, Sendable {
    public var role: AIChatRole
    public var content: String

    public init(role: AIChatRole, content: String) {
        self.role = role
        self.content = content
    }
}

public struct AITurnRequest: Sendable {
    public var turnID: UUID
    public var conversationKey: String
    /// When set, coding-agent providers (`agy`, `claude`, `codex`) resume this native session
    /// instead of creating a new session or re-sending history.
    public var resumeSessionID: String?
    /// Optional working directory for CLI coding agents so sessions stay grouped per project.
    public var workingDirectory: String?
    public var systemPrompt: String
    public var history: [AIHistoryMessage]
    public var userPrompt: String
    public var imageAttachments: [AIImageAttachment]
    public var settings: AIProviderSettings
    public var apiKey: String?
    public var timeoutSeconds: TimeInterval

    public init(
        turnID: UUID = UUID(),
        conversationKey: String,
        resumeSessionID: String? = nil,
        workingDirectory: String? = nil,
        systemPrompt: String,
        history: [AIHistoryMessage] = [],
        userPrompt: String,
        imageAttachments: [AIImageAttachment] = [],
        settings: AIProviderSettings,
        apiKey: String? = nil,
        timeoutSeconds: TimeInterval = 180
    ) {
        self.turnID = turnID
        self.conversationKey = conversationKey
        self.resumeSessionID = resumeSessionID
        self.workingDirectory = workingDirectory
        self.systemPrompt = systemPrompt
        self.history = history
        self.userPrompt = userPrompt
        self.imageAttachments = imageAttachments
        self.settings = settings
        self.apiKey = apiKey
        self.timeoutSeconds = timeoutSeconds
    }
}

/// Metadata for a conversation owned natively by a coding agent (e.g. `agy` ACP `session/list`).
public struct ExternalSessionSummary: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var sessionID: String
    public var provider: AIProviderKind
    public var title: String
    public var cwd: String?
    public var updatedAt: TimeInterval?

    public var id: String { "\(provider.rawValue):\(sessionID)" }

    public init(
        sessionID: String,
        provider: AIProviderKind,
        title: String,
        cwd: String? = nil,
        updatedAt: TimeInterval? = nil
    ) {
        self.sessionID = sessionID
        self.provider = provider
        self.title = title
        self.cwd = cwd
        self.updatedAt = updatedAt
    }
}

/// Lightweight Excalidraw-only UI annotations for externally linked coding-agent sessions.
/// Never duplicates message text (the coding agent owns the transcript).
public struct AIConversationSidecar: Codable, Equatable, Sendable {
    /// Maps 0-based user turn index -> attached diagram quotes (geometry + crop PNG paths).
    public var quotesByUserTurn: [Int: [DiagramQuote]]
    /// Maps 0-based assistant turn index -> `[proposalTitle: status]`.
    public var proposalStatusesByAssistantTurn: [Int: [String: ProposalStatus]]

    public var isEmpty: Bool {
        quotesByUserTurn.isEmpty && proposalStatusesByAssistantTurn.isEmpty
    }

    public init(
        quotesByUserTurn: [Int: [DiagramQuote]] = [:],
        proposalStatusesByAssistantTurn: [Int: [String: ProposalStatus]] = [:]
    ) {
        self.quotesByUserTurn = quotesByUserTurn
        self.proposalStatusesByAssistantTurn = proposalStatusesByAssistantTurn
    }
}

public protocol AIStreamingBackend: Sendable {
    func streamTurn(_ request: AITurnRequest) -> AsyncThrowingStream<AIStreamEvent, Error>
    func cancel(turnID: UUID) async
    func healthCheck(settings: AIProviderSettings, apiKey: String?) async -> AIProviderHealth
    func shutdown() async
}

// MARK: - Diagram Quotes

public struct CodablePoint: Codable, Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public init(_ cgPoint: CGPoint) {
        self.x = Double(cgPoint.x)
        self.y = Double(cgPoint.y)
    }

    public var cgPoint: CGPoint { CGPoint(x: x, y: y) }
}

public struct CodableRect: Codable, Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(_ cgRect: CGRect) {
        let std = cgRect.standardized
        self.x = Double(std.minX)
        self.y = Double(std.minY)
        self.width = Double(std.width)
        self.height = Double(std.height)
    }

    public var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}

public enum DiagramQuoteKind: String, Codable, Equatable, Hashable, Sendable {
    case selection
    case lassoRegion = "lasso_region"
}

public struct DiagramQuote: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: String
    public var projectSlug: String
    public var sceneSlug: String
    public var sceneName: String
    public var kind: DiagramQuoteKind
    public var elementIDs: [String]
    public var boundingBox: CodableRect
    public var lassoPoints: [CodablePoint]
    public var label: String
    public var summaryText: String
    public var cropImageRelPath: String?
    public var createdAt: TimeInterval

    public init(
        id: String = UUID().uuidString,
        projectSlug: String,
        sceneSlug: String,
        sceneName: String,
        kind: DiagramQuoteKind,
        elementIDs: [String],
        boundingBox: CodableRect,
        lassoPoints: [CodablePoint] = [],
        label: String,
        summaryText: String,
        cropImageRelPath: String? = nil,
        createdAt: TimeInterval = Date().timeIntervalSince1970
    ) {
        self.id = id
        self.projectSlug = projectSlug
        self.sceneSlug = sceneSlug
        self.sceneName = sceneName
        self.kind = kind
        self.elementIDs = elementIDs
        self.boundingBox = boundingBox
        self.lassoPoints = lassoPoints
        self.label = label
        self.summaryText = summaryText
        self.cropImageRelPath = cropImageRelPath
        self.createdAt = createdAt
    }
}

// MARK: - Canvas Edit Proposals (One-Click Apply + Atomic Undo)

public enum ProposalStatus: String, Codable, Equatable, Hashable, Sendable {
    case pending
    case applied
    case dismissed
}

public enum ProposalPlacement: String, Codable, Equatable, Hashable, Sendable {
    case besideExisting = "beside_existing"
    case belowExisting = "below_existing"
    case nearQuoted = "near_quoted"
    case replaceQuoted = "replace_quoted"
}

public struct AddElementSpec: Codable, Equatable, Hashable, Sendable {
    public var type: String
    public var text: String?
    public var x: Double?
    public var y: Double?
    public var width: Double?
    public var height: Double?
    public var strokeColor: String?
    public var backgroundColor: String?
    public var fillStyle: String?
    public var roughness: Double?
    public var fromElementID: String?
    public var toElementID: String?

    public init(
        type: String,
        text: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        width: Double? = nil,
        height: Double? = nil,
        strokeColor: String? = nil,
        backgroundColor: String? = nil,
        fillStyle: String? = nil,
        roughness: Double? = nil,
        fromElementID: String? = nil,
        toElementID: String? = nil
    ) {
        self.type = type
        self.text = text
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.strokeColor = strokeColor
        self.backgroundColor = backgroundColor
        self.fillStyle = fillStyle
        self.roughness = roughness
        self.fromElementID = fromElementID
        self.toElementID = toElementID
    }
}

public enum CanvasEditOperation: Codable, Equatable, Hashable, Sendable {
    case addDiagramSnippet(format: DiagramCodeFormat, code: String, placement: ProposalPlacement)
    case addElement(AddElementSpec)
    case updateElements(
        elementIDs: [String],
        text: String?,
        strokeColor: String?,
        backgroundColor: String?,
        strokeWidth: Double?,
        roughness: Double?,
        opacity: Double?
    )
    case deleteElements(elementIDs: [String])
}

public struct CanvasEditProposal: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var summary: String
    public var operations: [CanvasEditOperation]
    public var status: ProposalStatus
    public var appliedAt: TimeInterval?

    public init(
        id: String = UUID().uuidString,
        title: String,
        summary: String,
        operations: [CanvasEditOperation],
        status: ProposalStatus = .pending,
        appliedAt: TimeInterval? = nil
    ) {
        self.id = id
        self.title = title
        self.summary = summary
        self.operations = operations
        self.status = status
        self.appliedAt = appliedAt
    }

    public var affectedElementIDs: Set<String> {
        var ids = Set<String>()
        for op in operations {
            switch op {
            case .updateElements(let elementIDs, _, _, _, _, _, _):
                ids.formUnion(elementIDs)
            case .deleteElements(let elementIDs):
                ids.formUnion(elementIDs)
            case .addElement(let spec):
                if let from = spec.fromElementID { ids.insert(from) }
                if let to = spec.toElementID { ids.insert(to) }
            case .addDiagramSnippet:
                break
            }
        }
        return ids
    }
}

// MARK: - Conversations & Messages

public enum AIChatRole: String, Codable, Equatable, Hashable, Sendable {
    case user
    case assistant
    case system
}

public struct AIChatMessage: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: String
    public var role: AIChatRole
    public var content: String
    public var thinking: String?
    public var quotes: [DiagramQuote]
    public var proposals: [CanvasEditProposal]
    public var providerKind: AIProviderKind?
    public var modelID: String?
    public var createdAt: TimeInterval
    public var isError: Bool

    public init(
        id: String = UUID().uuidString,
        role: AIChatRole,
        content: String,
        thinking: String? = nil,
        quotes: [DiagramQuote] = [],
        proposals: [CanvasEditProposal] = [],
        providerKind: AIProviderKind? = nil,
        modelID: String? = nil,
        createdAt: TimeInterval = Date().timeIntervalSince1970,
        isError: Bool = false
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.thinking = thinking
        self.quotes = quotes
        self.proposals = proposals
        self.providerKind = providerKind
        self.modelID = modelID
        self.createdAt = createdAt
        self.isError = isError
    }
}

public struct AIConversationSummary: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: String
    public var projectSlug: String
    public var primarySceneSlug: String?
    public var primarySceneName: String?
    public var title: String
    public var isTitleUserEdited: Bool
    public var messageCount: Int
    public var pinned: Bool
    public var linkedProvider: AIProviderKind?
    public var linkedSessionID: String?
    public var linkedWorkingDirectory: String?
    public var createdAt: TimeInterval
    public var updatedAt: TimeInterval

    /// True when the conversation transcript lives natively in a coding agent (`agy`, `claude`, or `codex`)
    /// rather than duplicating `<conv-id>.json` message history locally.
    public var isExternallyLinked: Bool {
        guard let linkedProvider, linkedProvider.isCodingAgentCLI else { return false }
        return !(linkedSessionID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    /// CLI command to open or resume this exact conversation in Terminal.
    public var resumeCLICommand: String? {
        guard let sid = linkedSessionID, !sid.isEmpty else { return nil }
        switch linkedProvider {
        case .antigravityACP:
            return "agy -r \(sid)"
        case .claudeCodeCLI:
            return "claude --resume \(sid)"
        case .codexCLI:
            return "codex resume \(sid)"
        default:
            return nil
        }
    }

    public init(
        id: String = UUID().uuidString,
        projectSlug: String,
        primarySceneSlug: String? = nil,
        primarySceneName: String? = nil,
        title: String = "New Conversation",
        isTitleUserEdited: Bool = false,
        messageCount: Int = 0,
        pinned: Bool = false,
        linkedProvider: AIProviderKind? = nil,
        linkedSessionID: String? = nil,
        linkedWorkingDirectory: String? = nil,
        createdAt: TimeInterval = Date().timeIntervalSince1970,
        updatedAt: TimeInterval = Date().timeIntervalSince1970
    ) {
        self.id = id
        self.projectSlug = projectSlug
        self.primarySceneSlug = primarySceneSlug
        self.primarySceneName = primarySceneName
        self.title = title
        self.isTitleUserEdited = isTitleUserEdited
        self.messageCount = messageCount
        self.pinned = pinned
        self.linkedProvider = linkedProvider
        self.linkedSessionID = linkedSessionID
        self.linkedWorkingDirectory = linkedWorkingDirectory
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct AIConversation: Codable, Identifiable, Equatable, Sendable {
    public var summary: AIConversationSummary
    public var messages: [AIChatMessage]

    public var id: String { summary.id }

    public init(summary: AIConversationSummary, messages: [AIChatMessage] = []) {
        self.summary = summary
        self.messages = messages
    }
}

// MARK: - Long-Term Memory ("Dreaming")

public struct CachedSceneSummary: Codable, Equatable, Hashable, Sendable {
    public var sceneSlug: String
    public var sceneName: String
    public var sceneUpdatedAt: UInt64
    public var summary: String
    public var elementCount: Int
    public var updatedAt: TimeInterval

    public init(
        sceneSlug: String,
        sceneName: String,
        sceneUpdatedAt: UInt64,
        summary: String,
        elementCount: Int,
        updatedAt: TimeInterval = Date().timeIntervalSince1970
    ) {
        self.sceneSlug = sceneSlug
        self.sceneName = sceneName
        self.sceneUpdatedAt = sceneUpdatedAt
        self.summary = summary
        self.elementCount = elementCount
        self.updatedAt = updatedAt
    }
}

public struct DreamLogEntry: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: String
    public var projectSlug: String
    public var dreamedAt: TimeInterval
    public var conversationsProcessed: Int
    public var scenesRefreshed: Int
    public var digest: String

    public init(
        id: String = UUID().uuidString,
        projectSlug: String,
        dreamedAt: TimeInterval = Date().timeIntervalSince1970,
        conversationsProcessed: Int,
        scenesRefreshed: Int,
        digest: String
    ) {
        self.id = id
        self.projectSlug = projectSlug
        self.dreamedAt = dreamedAt
        self.conversationsProcessed = conversationsProcessed
        self.scenesRefreshed = scenesRefreshed
        self.digest = digest
    }
}

public struct DreamState: Codable, Equatable, Sendable {
    public var lastDreamedAt: TimeInterval?
    /// Maps `"<projectSlug>/<conversationID>"` -> last consolidated conversation `updatedAt`.
    public var dreamedConversationWatermarks: [String: TimeInterval]
    /// Rolling recent dream log (capped to latest 25 entries).
    public var log: [DreamLogEntry]

    public init(
        lastDreamedAt: TimeInterval? = nil,
        dreamedConversationWatermarks: [String: TimeInterval] = [:],
        log: [DreamLogEntry] = []
    ) {
        self.lastDreamedAt = lastDreamedAt
        self.dreamedConversationWatermarks = dreamedConversationWatermarks
        self.log = log
    }
}

public struct AIMemorySnapshot: Equatable, Sendable {
    public var globalMemory: String
    public var projectMemory: String
    public var sceneSummaries: [String: CachedSceneSummary]
    public var dreamState: DreamState

    public init(
        globalMemory: String = "",
        projectMemory: String = "",
        sceneSummaries: [String: CachedSceneSummary] = [:],
        dreamState: DreamState = DreamState()
    ) {
        self.globalMemory = globalMemory
        self.projectMemory = projectMemory
        self.sceneSummaries = sceneSummaries
        self.dreamState = dreamState
    }
}
