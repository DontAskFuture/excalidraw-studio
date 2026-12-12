import CryptoKit
import Foundation
import os

#if os(macOS)
import Darwin
#endif

// MARK: - Type-Preserving JSON-RPC 2.0 ID

/// Preserves exact JSON-RPC wire type (`Int` vs `String`).
/// `agy acp` sends string IDs on server-originated `session/request_permission` requests
/// while client requests use integer IDs; echoing the exact wire type is required.
public enum ACPJSONRPCID: Codable, Sendable, Hashable, CustomStringConvertible {
    case int(Int)
    case string(String)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let intVal = try? container.decode(Int.self) {
            self = .int(intVal)
        } else if let strVal = try? container.decode(String.self) {
            self = .string(strVal)
        } else {
            throw DecodingError.typeMismatch(
                ACPJSONRPCID.self,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "JSON-RPC id must be int or string")
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .int(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        }
    }

    public var description: String {
        switch self {
        case .int(let v): return "\(v)"
        case .string(let s): return "\"\(s)\""
        }
    }

    public static func fromJSONObject(_ value: Any?) -> ACPJSONRPCID? {
        if let str = value as? String { return .string(str) }
        if let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
            return .int(num.intValue)
        }
        return nil
    }

    public var jsonObjectValue: Any {
        switch self {
        case .int(let v): return v
        case .string(let s): return s
        }
    }
}

// MARK: - Pure Parsers (Cross-Platform & Unit Testable)

public enum AntigravityACPParser {
    /// Splits combined model descriptors like `"gemini-3.8-flash-medium"` into
    /// `(baseModel: "gemini-3.8-flash", thoughtLevel: "medium")`.
    public static func parseModelAndThoughtLevel(
        modelID: String?,
        fallbackEffort: AIReasoningEffort
    ) -> (baseModel: String, thoughtLevel: String) {
        let defaultThought = fallbackEffort.rawValue
        guard let raw = modelID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return ("gemini-4-carbon", defaultThought)
        }
        for suffix in ["xhigh", "high", "medium", "low"] {
            let token = "-\(suffix)"
            if raw.hasSuffix(token) && raw.count > token.count {
                return (String(raw.dropLast(token.count)), suffix)
            }
        }
        return (raw, defaultThought)
    }

    /// Parses stdout of `agy models` supporting both tab-separated and multi-space aligned columns,
    /// stripping carriage-return spinner frames (e.g. `\r⠋ Fetching available models...\rgemini-4-neon-high  Gemini 4 Neon`).
    public static func parseAvailableModelsOutput(_ stdout: String) -> [AIModelDescriptor] {
        var results: [AIModelDescriptor] = []
        var seen = Set<String>()

        for rawLine in stdout.split(separator: "\n") {
            // Strip terminal spinner updates separated by `\r`.
            let finalSegment = rawLine.split(separator: "\r", omittingEmptySubsequences: true).last.map(String.init) ?? String(rawLine)
            let line = finalSegment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            guard !line.lowercased().contains("fetching available models") else { continue }

            let id: String
            let displayName: String
            if let tabIdx = line.firstIndex(of: "\t") {
                id = String(line[..<tabIdx]).trimmingCharacters(in: .whitespaces)
                displayName = String(line[line.index(after: tabIdx)...]).trimmingCharacters(in: .whitespaces)
            } else if let spaceRange = line.range(of: #"\s{2,}"#, options: .regularExpression) {
                id = String(line[..<spaceRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                displayName = String(line[spaceRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            } else {
                id = line
                displayName = line
            }

            guard !id.isEmpty,
                  !id.contains(" "),
                  id.contains("-") || id.contains("_") || id.contains("."),
                  !seen.contains(id) else {
                continue
            }
            seen.insert(id)

            let resolvedName = displayName.isEmpty ? id : displayName
            let lower = id.lowercased()
            let tier: AIModelTier
            if lower.contains("flash") || lower.hasSuffix("-low") {
                tier = .fast
            } else if lower.contains("opus") || lower.contains("neon") || lower.hasSuffix("-high") || lower.hasSuffix("-xhigh") {
                tier = .deep
            } else {
                tier = .balanced
            }
            results.append(AIModelDescriptor(id: id, displayName: resolvedName, tier: tier))
        }
        return results
    }

    /// Parses `session/list` JSON-RPC result into `[ExternalSessionSummary]`.
    public static func parseSessionListResult(_ result: [String: Any]) -> [ExternalSessionSummary] {
        guard let rawSessions = result["sessions"] as? [[String: Any]] else { return [] }
        let isoWithFrac = ISO8601DateFormatter()
        isoWithFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()
        isoPlain.formatOptions = [.withInternetDateTime]

        var items: [ExternalSessionSummary] = []
        for entry in rawSessions {
            guard let sid = entry["sessionId"] as? String, !sid.isEmpty else { continue }
            let rawTitle = (entry["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let title = rawTitle.isEmpty ? "agy Session \(sid.prefix(8))" : String(rawTitle.prefix(80))
            let cwd = entry["cwd"] as? String
            var updatedAt: TimeInterval?
            if let tsStr = entry["updatedAt"] as? String {
                updatedAt = (isoWithFrac.date(from: tsStr) ?? isoPlain.date(from: tsStr))?.timeIntervalSince1970
            }
            items.append(ExternalSessionSummary(
                sessionID: sid,
                provider: .antigravityACP,
                title: title,
                cwd: cwd,
                updatedAt: updatedAt
            ))
        }
        return items.sorted { ($0.updatedAt ?? 0) > ($1.updatedAt ?? 0) }
    }

    /// Reconstructs clean `[AIChatMessage]` turns from ACP `session/load` replayed `session/update` chunks.
    public static func buildMessagesFromReplayedChunks(
        _ chunks: [(kind: String, text: String)],
        sidecar: AIConversationSidecar = AIConversationSidecar(),
        modelID: String? = nil
    ) -> [AIChatMessage] {
        enum BuilderRole { case user, assistant }
        var messages: [AIChatMessage] = []
        var activeRole: BuilderRole?
        var accText = ""
        var accThinking = ""
        var userTurnIndex = 0
        var assistantTurnIndex = 0

        func flush() {
            guard let role = activeRole else { return }
            let rawText = accText.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawThinking = accThinking.trimmingCharacters(in: .whitespacesAndNewlines)
            activeRole = nil
            accText = ""
            accThinking = ""
            guard !rawText.isEmpty || !rawThinking.isEmpty else { return }

            switch role {
            case .user:
                let displayUser = stripContextWrapperFromUserPrompt(rawText)
                let quotes = sidecar.quotesByUserTurn[userTurnIndex] ?? []
                messages.append(AIChatMessage(
                    id: "agy-u-\(userTurnIndex)",
                    role: .user,
                    content: displayUser,
                    quotes: quotes
                ))
                userTurnIndex += 1

            case .assistant:
                let parsed = CanvasProposalEngine.parseAssistantResponse(rawText)
                let savedStatuses = sidecar.proposalStatusesByAssistantTurn[assistantTurnIndex] ?? [:]
                let hydratedProposals: [CanvasEditProposal] = parsed.proposals.map { prop in
                    var copy = prop
                    if let saved = savedStatuses[prop.title] {
                        copy.status = saved
                    }
                    return copy
                }
                messages.append(AIChatMessage(
                    id: "agy-a-\(assistantTurnIndex)",
                    role: .assistant,
                    content: parsed.displayText.isEmpty ? rawText : parsed.displayText,
                    thinking: rawThinking.isEmpty ? nil : rawThinking,
                    proposals: hydratedProposals,
                    providerKind: .antigravityACP,
                    modelID: modelID
                ))
                assistantTurnIndex += 1
            }
        }

        for chunk in chunks {
            switch chunk.kind {
            case "user_message_chunk":
                if activeRole != .user {
                    flush()
                    activeRole = .user
                }
                accText += chunk.text
            case "agent_thought_chunk":
                if activeRole != .assistant {
                    flush()
                    activeRole = .assistant
                }
                accThinking += chunk.text
            case "agent_message_chunk":
                if activeRole != .assistant {
                    flush()
                    activeRole = .assistant
                }
                accText += chunk.text
            default:
                break
            }
        }
        flush()
        return messages
    }

    /// Strips our injected `## Quoted Diagram Context ... ## User Message\n` prefix when displaying
    /// replayed user messages from `agy` `session/load`.
    public static func stripContextWrapperFromUserPrompt(_ raw: String) -> String {
        let marker = "## User Message\n"
        if let range = raw.range(of: marker) {
            let extracted = String(raw[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !extracted.isEmpty {
                return extracted
            }
        }
        return raw
    }

    /// Builds an auto-deny JSON-RPC response for server-originated `session/request_permission`
    /// echoing the exact `ACPJSONRPCID` wire type.
    public static func buildPermissionDenyResponse(
        requestID: ACPJSONRPCID,
        params: [String: Any]
    ) -> [String: Any] {
        let options = params["options"] as? [[String: Any]] ?? []
        let rejectOptionID: String? = options.first { opt in
            let kind = opt["kind"] as? String
            return kind == "reject_once" || kind == "reject_always"
        }?["optionId"] as? String

        let outcome: [String: Any] = rejectOptionID.map {
            ["outcome": "selected", "optionId": $0]
        } ?? ["outcome": "cancelled"]

        return [
            "jsonrpc": "2.0",
            "id": requestID.jsonObjectValue,
            "result": ["outcome": outcome]
        ]
    }
}

#if os(macOS)

// MARK: - Non-Blocking Async Stdout Line Channel & Stderr Ring Buffer

private final class BoundedStderrBuffer: Sendable {
    private struct State: Sendable {
        var bytes: [UInt8] = []
        let capacity: Int
    }

    private let lock: OSAllocatedUnfairLock<State>

    init(capacity: Int = 8 * 1024) {
        self.lock = OSAllocatedUnfairLock(initialState: State(bytes: [], capacity: max(256, capacity)))
    }

    func append(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.withLock { state in
            if data.count >= state.capacity {
                let tailStart = data.index(data.endIndex, offsetBy: -state.capacity)
                state.bytes = Array(data[tailStart..<data.endIndex])
            } else {
                state.bytes.append(contentsOf: data)
                if state.bytes.count > state.capacity {
                    state.bytes.removeFirst(state.bytes.count - state.capacity)
                }
            }
        }
    }

    func tailString() -> String {
        let bytes = lock.withLock { $0.bytes }
        return String(decoding: bytes, as: UTF8.self)
    }
}

private final class ACPAsyncLineChannel: Sendable {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Data?, Error>
    }

    private struct State {
        var buffer: [Data] = []
        var head: Int = 0
        var isFinished: Bool = false
        var failure: Error?
        var waiter: Waiter?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func push(_ line: Data) {
        let cont: CheckedContinuation<Data?, Error>? = lock.withLock { state in
            guard !state.isFinished && state.failure == nil else { return nil }
            if let waiter = state.waiter {
                state.waiter = nil
                return waiter.continuation
            }
            state.buffer.append(line)
            return nil
        }
        cont?.resume(returning: line)
    }

    func finish() {
        let cont: CheckedContinuation<Data?, Error>? = lock.withLock { state in
            state.isFinished = true
            let w = state.waiter
            state.waiter = nil
            return w?.continuation
        }
        cont?.resume(returning: nil)
    }

    func nextLine() async throws -> Data? {
        if let immediate: Result<Data?, Error> = lock.withLock({ state in
            if state.head < state.buffer.count {
                let item = state.buffer[state.head]
                state.head += 1
                if state.head > 64 && state.head * 2 >= state.buffer.count {
                    state.buffer.removeFirst(state.head)
                    state.head = 0
                }
                return .success(item)
            }
            if let failure = state.failure { return .failure(failure) }
            if state.isFinished { return .success(nil) }
            return nil
        }) {
            return try immediate.get()
        }

        if Task.isCancelled { throw CancellationError() }

        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enum Decision {
                    case line(Data)
                    case eof
                    case err(Error)
                    case parked
                }
                let decision: Decision = lock.withLock { state in
                    if state.head < state.buffer.count {
                        let item = state.buffer[state.head]
                        state.head += 1
                        return .line(item)
                    }
                    if let failure = state.failure { return .err(failure) }
                    if state.isFinished { return .eof }
                    if Task.isCancelled { return .err(CancellationError()) }
                    state.waiter = Waiter(id: waiterID, continuation: continuation)
                    return .parked
                }
                switch decision {
                case .line(let d): continuation.resume(returning: d)
                case .eof: continuation.resume(returning: nil)
                case .err(let e): continuation.resume(throwing: e)
                case .parked: break
                }
            }
        } onCancel: {
            let cont: CheckedContinuation<Data?, Error>? = lock.withLock { state in
                if let waiter = state.waiter, waiter.id == waiterID {
                    state.waiter = nil
                    return waiter.continuation
                }
                return nil
            }
            cont?.resume(throwing: CancellationError())
        }
    }
}

private final class ManagedACPProcess: @unchecked Sendable {
    let process: Process
    let stdinPipe: Pipe
    let stdoutPipe: Pipe
    let stderrPipe: Pipe
    let sandboxDir: URL
    let lineChannel = ACPAsyncLineChannel()
    let stderrBuffer = BoundedStderrBuffer()
    private let stdoutAccumLock = OSAllocatedUnfairLock(initialState: Data())
    private let writeLock = NSLock()

    init(executablePath: String, arguments: [String], sandboxDir: URL) throws {
        self.sandboxDir = sandboxDir
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = arguments
        proc.currentDirectoryURL = sandboxDir

        var env = ProcessInfo.processInfo.environment
        let extraPaths = [
            "\(NSHomeDirectory())/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin"
        ]
        let existingPath = env["PATH"] ?? ""
        env["PATH"] = (extraPaths + [existingPath]).filter { !$0.isEmpty }.joined(separator: ":")
        proc.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        self.process = proc
        self.stdinPipe = inPipe
        self.stdoutPipe = outPipe
        self.stderrPipe = errPipe

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                let trailing: Data = self.stdoutAccumLock.withLock { buf in
                    let rem = buf
                    buf.removeAll(keepingCapacity: false)
                    return rem
                }
                if !trailing.isEmpty {
                    self.lineChannel.push(trailing)
                }
                self.lineChannel.finish()
                return
            }

            let lines: [Data] = self.stdoutAccumLock.withLock { buf in
                buf.append(chunk)
                var extracted: [Data] = []
                while let nlIndex = buf.firstIndex(of: 0x0A) {
                    var line = Data(buf[buf.startIndex..<nlIndex])
                    if line.last == 0x0D { line.removeLast() }
                    extracted.append(line)
                    buf.removeSubrange(buf.startIndex...nlIndex)
                }
                return extracted
            }
            for line in lines where !line.isEmpty {
                self.lineChannel.push(line)
            }
        }

        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self.stderrBuffer.append(chunk)
        }

        try proc.run()
    }

    var isRunning: Bool {
        process.isRunning
    }

    func writeJSONObject(_ object: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
        data.append(0x0A)
        writeLock.lock()
        defer { writeLock.unlock() }
        try stdinPipe.fileHandleForWriting.write(contentsOf: data)
    }

    func nextLine(timeoutSeconds: TimeInterval) async throws -> Data? {
        let clamped = max(0.5, timeoutSeconds)
        return try await withThrowingTaskGroup(of: Data?.self) { group in
            group.addTask { [lineChannel] in
                try await lineChannel.nextLine()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
                throw AIProviderError.timeout(clamped)
            }
            guard let first = try await group.next() else {
                group.cancelAll()
                return nil
            }
            group.cancelAll()
            return first
        }
    }

    func terminate() {
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        try? stdinPipe.fileHandleForWriting.close()
        if process.isRunning {
            process.terminate()
        }
        lineChannel.finish()
        try? FileManager.default.removeItem(at: sandboxDir)
    }
}

#endif

// MARK: - AntigravityACPProvider

/// Warm sandboxed Antigravity CLI (`agy`) provider communicating over ACP JSON-RPC 2.0 stdio:
/// `agy acp --stdio --sandbox --disable-telemetry --include-default-customizations=false`
///
/// Keeps one warm worker per active conversation key (reaped after idle or when AI Chat is disabled),
/// auto-denies any unpermitted tool calls, supports `agy models` discovery, model + thought_level switching,
/// native ACP image content blocks when advertised by `initialize`, and instant `session/cancel`.
public actor AntigravityACPProvider: AIStreamingBackend {
    public static let acpArguments: [String] = [
        "acp",
        "--stdio",
        "--sandbox",
        "--disable-telemetry",
        "--include-default-customizations=false"
    ]

    private static let closedWorldPreamble: String =
        "You are Excalidraw Studio's embedded diagram AI assistant operating in closed-world chat mode. " +
        "Do NOT call shell, filesystem, or web tools. Reason solely from the provided diagram context, " +
        "quoted regions/images, project memory, and conversation history."

    #if os(macOS)
    private struct WarmWorker {
        let process: ManagedACPProcess
        var nextRequestID: Int
        var sessionID: String?
        var systemPromptHash: String?
        var currentModel: String?
        var currentThoughtLevel: String?
        var supportsImageBlocks: Bool
        var turnsCompleted: Int
        var lastUsedAt: Date
        var isBusy: Bool
    }

    private var workers: [String: WarmWorker] = [:]
    private var activeTurnTasks: [UUID: Task<Void, Never>] = [:]
    private var activeTurnKeys: [UUID: String] = [:]
    private var idleReaperTask: Task<Void, Never>?
    #endif

    // MARK: - Native agy Session Discovery & History Replay (`session/list`, `session/load`)

    /// Lists existing saved conversations natively from `agy` via ACP `session/list`.
    public func listSessions(settings: AIProviderSettings) async throws -> [ExternalSessionSummary] {
        #if os(macOS)
        var worker = try await acquireWorker(
            for: "__session_browser__",
            customBinaryPath: settings.customBinaryPath
        )
        defer {
            markWorkerIdle(for: "__session_browser__", updatedWorker: worker, incrementTurns: false)
            scheduleIdleReaperIfNeeded()
        }

        let listID = ACPJSONRPCID.int(worker.nextRequestID)
        worker.nextRequestID += 1
        let req: [String: Any] = [
            "jsonrpc": "2.0",
            "id": listID.jsonObjectValue,
            "method": "session/list",
            "params": [String: Any]()
        ]
        try worker.process.writeJSONObject(req)
        let resp = try await readUntilResponse(
            targetID: listID,
            sessionID: nil,
            process: worker.process,
            timeoutSeconds: 15.0,
            continuation: nil
        )
        if let err = resp["error"] as? [String: Any] {
            throw AIProviderError.protocolError(err["message"] as? String ?? "ACP session/list failed")
        }
        let result = resp["result"] as? [String: Any] ?? [:]
        return AntigravityACPParser.parseSessionListResult(result)
        #else
        throw AIProviderError.unsupportedOnPlatform(.antigravityACP)
        #endif
    }

    /// Loads & replays full conversation history natively from `agy` via ACP `session/load`,
    /// binding the warm worker for `conversationKey` to `sessionID` so follow-up turns resume seamlessly.
    public func loadSessionHistory(
        sessionID: String,
        conversationKey: String,
        settings: AIProviderSettings,
        sidecar: AIConversationSidecar = AIConversationSidecar()
    ) async throws -> [AIChatMessage] {
        #if os(macOS)
        var worker = try await acquireWorker(
            for: conversationKey,
            customBinaryPath: settings.customBinaryPath
        )
        var replayedChunks: [(kind: String, text: String)] = []

        do {
            let loadID = ACPJSONRPCID.int(worker.nextRequestID)
            worker.nextRequestID += 1
            let req: [String: Any] = [
                "jsonrpc": "2.0",
                "id": loadID.jsonObjectValue,
                "method": "session/load",
                "params": [
                    "sessionId": sessionID,
                    "cwd": worker.process.sandboxDir.path,
                    "mcpServers": [Any]()
                ]
            ]
            try worker.process.writeJSONObject(req)
            let resp = try await readUntilResponse(
                targetID: loadID,
                sessionID: sessionID,
                process: worker.process,
                timeoutSeconds: 20.0,
                continuation: nil,
                replaySink: { kind, text in
                    replayedChunks.append((kind: kind, text: text))
                }
            )
            if let err = resp["error"] as? [String: Any] {
                markWorkerIdle(for: conversationKey, updatedWorker: worker, incrementTurns: false)
                throw AIProviderError.protocolError(err["message"] as? String ?? "ACP session/load failed")
            }

            let result = resp["result"] as? [String: Any]
            let currentModel = (result?["models"] as? [String: Any])?["currentModelId"] as? String
            worker.sessionID = sessionID
            worker.currentModel = nil
            worker.currentThoughtLevel = nil
            markWorkerIdle(for: conversationKey, updatedWorker: worker, incrementTurns: false)
            scheduleIdleReaperIfNeeded()

            return AntigravityACPParser.buildMessagesFromReplayedChunks(
                replayedChunks,
                sidecar: sidecar,
                modelID: currentModel
            )
        } catch {
            evictWorker(for: conversationKey)
            throw error
        }
        #else
        throw AIProviderError.unsupportedOnPlatform(.antigravityACP)
        #endif
    }

    private let maxTurnsPerWorker: Int
    private let maxIdleSeconds: TimeInterval

    public init(maxTurnsPerWorker: Int = 20, maxIdleSeconds: TimeInterval = 300) {
        self.maxTurnsPerWorker = maxTurnsPerWorker
        self.maxIdleSeconds = maxIdleSeconds
    }

    // MARK: - Binary Resolution & Health Check

    public static func resolveBinaryPath(customPath: String = "") -> String? {
        #if os(macOS)
        let fm = FileManager.default
        let trimmed = customPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, fm.isExecutableFile(atPath: trimmed) {
            return trimmed
        }
        let candidates = [
            "\(NSHomeDirectory())/.local/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            "/usr/bin/agy"
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for dir in envPath.split(separator: ":") {
                let full = "\(dir)/agy"
                if fm.isExecutableFile(atPath: full) {
                    return full
                }
            }
        }
        return nil
        #else
        return nil
        #endif
    }

    public func healthCheck(settings: AIProviderSettings, apiKey: String?) async -> AIProviderHealth {
        #if os(macOS)
        guard let binaryPath = Self.resolveBinaryPath(customPath: settings.customBinaryPath) else {
            return AIProviderHealth(
                provider: .antigravityACP,
                status: .unavailable,
                diagnosticMessage: "Install Antigravity CLI (`agy`) or set a custom binary path."
            )
        }

        do {
            let output = try await Self.runOneShot(executablePath: binaryPath, arguments: ["models"], timeoutSeconds: 8.0)
            let models = AntigravityACPParser.parseAvailableModelsOutput(output.stdout)
            if output.exitCode == 0 && !models.isEmpty {
                return AIProviderHealth(
                    provider: .antigravityACP,
                    status: .healthy,
                    binaryPath: binaryPath,
                    availableModels: models,
                    diagnosticMessage: "Connected (\(models.count) models available)"
                )
            }
            let combined = (output.stderr + "\n" + output.stdout).lowercased()
            if combined.contains("login") || combined.contains("auth") || combined.contains("sign in") {
                return AIProviderHealth(
                    provider: .antigravityACP,
                    status: .unauthenticated,
                    binaryPath: binaryPath,
                    diagnosticMessage: "Run `agy` in Terminal to sign in first."
                )
            }
            return AIProviderHealth(
                provider: .antigravityACP,
                status: .unavailable,
                binaryPath: binaryPath,
                availableModels: AIProviderKind.antigravityACP.suggestedModels,
                diagnosticMessage: output.stderr.isEmpty ? "agy models exited with status \(output.exitCode)" : output.stderr
            )
        } catch {
            return AIProviderHealth(
                provider: .antigravityACP,
                status: .unavailable,
                binaryPath: binaryPath,
                diagnosticMessage: error.localizedDescription
            )
        }
        #else
        return AIProviderHealth(
            provider: .antigravityACP,
            status: .unavailable,
            diagnosticMessage: "Antigravity CLI (`agy`) is only available on macOS."
        )
        #endif
    }

    // MARK: - Streaming Turn

    public nonisolated func streamTurn(_ request: AITurnRequest) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            #if os(macOS)
            let task = Task {
                await self.executeTurn(request, continuation: continuation)
            }
            Task {
                await self.registerTurn(turnID: request.turnID, key: request.conversationKey, task: task)
            }
            continuation.onTermination = { _ in
                task.cancel()
                Task {
                    await self.cancel(turnID: request.turnID)
                }
            }
            #else
            continuation.finish(throwing: AIProviderError.unsupportedOnPlatform(.antigravityACP))
            #endif
        }
    }

    public func cancel(turnID: UUID) async {
        #if os(macOS)
        if let task = activeTurnTasks.removeValue(forKey: turnID) {
            task.cancel()
        }
        if let key = activeTurnKeys.removeValue(forKey: turnID) {
            if let worker = workers[key], let sid = worker.sessionID, worker.process.isRunning {
                let cancelNotif: [String: Any] = [
                    "jsonrpc": "2.0",
                    "method": "session/cancel",
                    "params": ["sessionId": sid]
                ]
                try? worker.process.writeJSONObject(cancelNotif)
            }
            evictWorker(for: key)
        }
        #endif
    }

    public func shutdown() async {
        #if os(macOS)
        idleReaperTask?.cancel()
        idleReaperTask = nil
        for (_, task) in activeTurnTasks {
            task.cancel()
        }
        activeTurnTasks.removeAll()
        activeTurnKeys.removeAll()
        for (_, worker) in workers {
            worker.process.terminate()
        }
        workers.removeAll()
        #endif
    }

    #if os(macOS)

    private func registerTurn(turnID: UUID, key: String, task: Task<Void, Never>) {
        activeTurnTasks[turnID] = task
        activeTurnKeys[turnID] = key
    }

    private func executeTurn(
        _ request: AITurnRequest,
        continuation: AsyncThrowingStream<AIStreamEvent, Error>.Continuation
    ) async {
        defer {
            activeTurnTasks.removeValue(forKey: request.turnID)
            activeTurnKeys.removeValue(forKey: request.turnID)
            scheduleIdleReaperIfNeeded()
        }

        do {
            var worker = try await acquireWorker(
                for: request.conversationKey,
                customBinaryPath: request.settings.customBinaryPath
            )
            let fullSystem = Self.composeSystemPrompt(request.systemPrompt)
            let (baseModel, thoughtLevel) = AntigravityACPParser.parseModelAndThoughtLevel(
                modelID: request.settings.resolvedModelID,
                fallbackEffort: request.settings.reasoningEffort
            )

            let sessionState = try await ensureSession(
                worker: &worker,
                resumeSessionID: request.resumeSessionID,
                fullSystemPrompt: fullSystem,
                baseModel: baseModel,
                thoughtLevel: thoughtLevel,
                continuation: continuation
            )

            guard let sessionID = worker.sessionID else {
                throw AIProviderError.protocolError("ACP session/new did not return a sessionId.")
            }

            // Stay inside the SAME `agy` session across turns! If diagram/memory context updated
            // since session creation (or after resuming a saved `agy` session), prepend fresh context.
            let composedUserPrompt: String
            if sessionState.resumedExistingSession || sessionState.systemContextChanged {
                composedUserPrompt = """
                ## Updated Diagram & Project Context
                \(request.systemPrompt)

                \(request.userPrompt)
                """
            } else if sessionState.createdFreshSession && !request.history.isEmpty {
                let historyBlock = request.history.suffix(12).map { msg -> String in
                    let roleLabel = msg.role == .user ? "User" : "Assistant"
                    return "\(roleLabel): \(msg.content)"
                }.joined(separator: "\n\n")
                composedUserPrompt = """
                Previous conversation turns for continuity:
                \(historyBlock)

                ## User Message
                \(request.userPrompt)
                """
            } else {
                composedUserPrompt = request.userPrompt
            }

            var promptBlocks: [[String: Any]] = [
                ["type": "text", "text": composedUserPrompt]
            ]
            if worker.supportsImageBlocks && request.settings.includeDiagramImage {
                for attachment in request.imageAttachments.prefix(3) {
                    promptBlocks.append([
                        "type": "image",
                        "data": attachment.data.base64EncodedString(),
                        "mimeType": attachment.mimeType
                    ])
                }
            }

            let promptReqID = ACPJSONRPCID.int(worker.nextRequestID)
            worker.nextRequestID += 1
            workers[request.conversationKey] = worker

            let promptPayload: [String: Any] = [
                "jsonrpc": "2.0",
                "id": promptReqID.jsonObjectValue,
                "method": "session/prompt",
                "params": [
                    "sessionId": sessionID,
                    "prompt": promptBlocks
                ]
            ]
            try worker.process.writeJSONObject(promptPayload)

            let responseObj = try await readUntilResponse(
                targetID: promptReqID,
                sessionID: sessionID,
                process: worker.process,
                timeoutSeconds: request.timeoutSeconds,
                continuation: continuation
            )

            if let rpcError = responseObj["error"] as? [String: Any] {
                let msg = rpcError["message"] as? String ?? "ACP session/prompt failed"
                markWorkerIdle(for: request.conversationKey, updatedWorker: worker, incrementTurns: false)
                throw AIProviderError.protocolError(msg)
            }

            let result = responseObj["result"] as? [String: Any]
            let usage = Self.parseUsage(from: result?["usage"] as? [String: Any])
            markWorkerIdle(for: request.conversationKey, updatedWorker: worker, incrementTurns: true)
            continuation.yield(.completed(usage: usage))
            continuation.finish()
        } catch is CancellationError {
            evictWorker(for: request.conversationKey)
            continuation.finish(throwing: AIProviderError.cancelled)
        } catch {
            evictWorker(for: request.conversationKey)
            continuation.finish(throwing: error)
        }
    }

    private func acquireWorker(for key: String, customBinaryPath: String) async throws -> WarmWorker {
        if var existing = workers[key] {
            if existing.process.isRunning && !existing.isBusy && !shouldRecycle(existing) {
                existing.isBusy = true
                existing.lastUsedAt = Date()
                workers[key] = existing
                return existing
            }
            if !existing.isBusy {
                evictWorker(for: key)
            }
        }

        // Keep at most 2 warm workers total to keep resident memory tiny.
        if workers.count >= 2 {
            let idleOldest = workers
                .filter { !$0.value.isBusy }
                .min { $0.value.lastUsedAt < $1.value.lastUsedAt }
            if let victimKey = idleOldest?.key {
                evictWorker(for: victimKey)
            }
        }

        guard let binaryPath = Self.resolveBinaryPath(customPath: customBinaryPath) else {
            throw AIProviderError.binaryNotFound("agy")
        }

        let sandboxDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("excalidraw-agy-sandbox-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandboxDir, withIntermediateDirectories: true)

        let process = try ManagedACPProcess(
            executablePath: binaryPath,
            arguments: Self.acpArguments,
            sandboxDir: sandboxDir
        )

        var worker = WarmWorker(
            process: process,
            nextRequestID: 1,
            sessionID: nil,
            systemPromptHash: nil,
            currentModel: nil,
            currentThoughtLevel: nil,
            supportsImageBlocks: false,
            turnsCompleted: 0,
            lastUsedAt: Date(),
            isBusy: true
        )

        let initID = ACPJSONRPCID.int(worker.nextRequestID)
        worker.nextRequestID += 1
        let initReq: [String: Any] = [
            "jsonrpc": "2.0",
            "id": initID.jsonObjectValue,
            "method": "initialize",
            "params": [
                "protocolVersion": 1,
                "clientCapabilities": [String: Any](),
                "clientInfo": [
                    "name": "excalidraw-studio",
                    "version": "0.2.0"
                ]
            ]
        ]

        do {
            try process.writeJSONObject(initReq)
            let initResp = try await readUntilResponse(
                targetID: initID,
                sessionID: nil,
                process: process,
                timeoutSeconds: 20.0,
                continuation: nil
            )
            if let err = initResp["error"] as? [String: Any] {
                process.terminate()
                throw AIProviderError.protocolError(err["message"] as? String ?? "ACP initialize failed")
            }
            if let result = initResp["result"] as? [String: Any],
               let agentCaps = result["agentCapabilities"] as? [String: Any],
               let promptCaps = agentCaps["promptCapabilities"] as? [String: Any],
               let imageSupported = promptCaps["image"] as? Bool {
                worker.supportsImageBlocks = imageSupported
            }
        } catch {
            process.terminate()
            throw error
        }

        workers[key] = worker
        return worker
    }

    private struct SessionEnsureState {
        var createdFreshSession: Bool = false
        var resumedExistingSession: Bool = false
        var systemContextChanged: Bool = false
    }

    private func ensureSession(
        worker: inout WarmWorker,
        resumeSessionID: String?,
        fullSystemPrompt: String,
        baseModel: String,
        thoughtLevel: String,
        continuation: AsyncThrowingStream<AIStreamEvent, Error>.Continuation
    ) async throws -> SessionEnsureState {
        let promptHash = Self.sha256Hex(fullSystemPrompt)
        var state = SessionEnsureState()

        // 1. If a linked `agy` sessionId is requested and not yet loaded on this worker, resume via `session/load`.
        if let resumeID = resumeSessionID, !resumeID.isEmpty, worker.sessionID != resumeID {
            let loadID = ACPJSONRPCID.int(worker.nextRequestID)
            worker.nextRequestID += 1
            let loadReq: [String: Any] = [
                "jsonrpc": "2.0",
                "id": loadID.jsonObjectValue,
                "method": "session/load",
                "params": [
                    "sessionId": resumeID,
                    "cwd": worker.process.sandboxDir.path,
                    "mcpServers": [Any]()
                ]
            ]
            try worker.process.writeJSONObject(loadReq)
            let loadResp = try await readUntilResponse(
                targetID: loadID,
                sessionID: resumeID,
                process: worker.process,
                timeoutSeconds: 20.0,
                continuation: nil
            )
            if loadResp["error"] == nil {
                worker.sessionID = resumeID
                worker.systemPromptHash = promptHash
                worker.currentModel = nil
                worker.currentThoughtLevel = nil
                state.resumedExistingSession = true
                let currentModel = ((loadResp["result"] as? [String: Any])?["models"] as? [String: Any])?["currentModelId"] as? String ?? baseModel
                continuation.yield(.sessionInitialized(sessionID: resumeID, model: currentModel))
            }
        }

        // 2. If no active session exists yet, create one via `session/new`.
        //    Once established, keep the SAME sessionId for the lifetime of the conversation!
        if worker.sessionID == nil {
            let newID = ACPJSONRPCID.int(worker.nextRequestID)
            worker.nextRequestID += 1

            let req: [String: Any] = [
                "jsonrpc": "2.0",
                "id": newID.jsonObjectValue,
                "method": "session/new",
                "params": [
                    "cwd": worker.process.sandboxDir.path,
                    "mcpServers": [Any](),
                    "_meta": [
                        "antigravity": [
                            "systemPrompt": [
                                "append": fullSystemPrompt
                            ]
                        ]
                    ]
                ]
            ]
            try worker.process.writeJSONObject(req)
            let resp = try await readUntilResponse(
                targetID: newID,
                sessionID: nil,
                process: worker.process,
                timeoutSeconds: 20.0,
                continuation: continuation
            )
            if let err = resp["error"] as? [String: Any] {
                throw AIProviderError.protocolError(err["message"] as? String ?? "ACP session/new failed")
            }
            guard let result = resp["result"] as? [String: Any],
                  let sid = result["sessionId"] as? String, !sid.isEmpty else {
                throw AIProviderError.protocolError("ACP session/new response missing sessionId.")
            }

            worker.sessionID = sid
            worker.systemPromptHash = promptHash
            worker.currentModel = nil
            worker.currentThoughtLevel = nil
            state.createdFreshSession = true

            let currentModel = (result["models"] as? [String: Any])?["currentModelId"] as? String ?? baseModel
            continuation.yield(.sessionInitialized(sessionID: sid, model: currentModel))
        } else if !state.resumedExistingSession && worker.systemPromptHash != promptHash {
            // Stay in the exact same `agy` session, flagging that updated diagram/memory context
            // should be included inline on this turn.
            worker.systemPromptHash = promptHash
            state.systemContextChanged = true
        }

        guard let sid = worker.sessionID else { return state }

        if worker.currentModel != baseModel {
            let cfgID = ACPJSONRPCID.int(worker.nextRequestID)
            worker.nextRequestID += 1
            let req: [String: Any] = [
                "jsonrpc": "2.0",
                "id": cfgID.jsonObjectValue,
                "method": "session/set_config_option",
                "params": ["sessionId": sid, "configId": "model", "value": baseModel]
            ]
            try worker.process.writeJSONObject(req)
            let resp = try await readUntilResponse(
                targetID: cfgID,
                sessionID: sid,
                process: worker.process,
                timeoutSeconds: 15.0,
                continuation: continuation
            )
            if resp["error"] == nil {
                worker.currentModel = baseModel
            }
        }

        if worker.currentThoughtLevel != thoughtLevel {
            let cfgID = ACPJSONRPCID.int(worker.nextRequestID)
            worker.nextRequestID += 1
            let req: [String: Any] = [
                "jsonrpc": "2.0",
                "id": cfgID.jsonObjectValue,
                "method": "session/set_config_option",
                "params": ["sessionId": sid, "configId": "thought_level", "value": thoughtLevel]
            ]
            try worker.process.writeJSONObject(req)
            let resp = try await readUntilResponse(
                targetID: cfgID,
                sessionID: sid,
                process: worker.process,
                timeoutSeconds: 15.0,
                continuation: continuation
            )
            if resp["error"] == nil {
                worker.currentThoughtLevel = thoughtLevel
            }
        }

        return state
    }

    private func readUntilResponse(
        targetID: ACPJSONRPCID,
        sessionID: String?,
        process: ManagedACPProcess,
        timeoutSeconds: TimeInterval,
        continuation: AsyncThrowingStream<AIStreamEvent, Error>.Continuation?,
        replaySink: ((String, String) -> Void)? = nil
    ) async throws -> [String: Any] {
        let deadline = ContinuousClock.now + .milliseconds(Int(max(1.0, timeoutSeconds) * 1000.0))

        while true {
            if Task.isCancelled { throw CancellationError() }
            let remaining = Self.remainingSeconds(until: deadline)
            if remaining <= 0 { throw AIProviderError.timeout(timeoutSeconds) }

            guard let lineData = try await process.nextLine(timeoutSeconds: remaining) else {
                let tail = process.stderrBuffer.tailString().trimmingCharacters(in: .whitespacesAndNewlines)
                let suffix = tail.isEmpty ? "" : " (\(tail.prefix(240)))"
                throw AIProviderError.protocolError("agy ACP exited before responding to request \(targetID)\(suffix)")
            }

            guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                continue
            }

            let method = obj["method"] as? String
            let messageID = ACPJSONRPCID.fromJSONObject(obj["id"])

            // 1. Server-originated JSON-RPC request -> always auto-deny in closed-world chat mode.
            if let method, let reqID = messageID {
                if method == "session/request_permission" {
                    let deny = AntigravityACPParser.buildPermissionDenyResponse(
                        requestID: reqID,
                        params: obj["params"] as? [String: Any] ?? [:]
                    )
                    try process.writeJSONObject(deny)
                } else {
                    let errResp: [String: Any] = [
                        "jsonrpc": "2.0",
                        "id": reqID.jsonObjectValue,
                        "error": ["code": -32601, "message": "Denied by Excalidraw Studio sandbox"]
                    ]
                    try process.writeJSONObject(errResp)
                }
                continue
            }

            // 2. Server-originated notification (`session/update`).
            if let method {
                if method == "session/update",
                   let params = obj["params"] as? [String: Any],
                   let update = params["update"] as? [String: Any],
                   let kind = update["sessionUpdate"] as? String {
                    switch kind {
                    case "user_message_chunk":
                        if let content = update["content"] as? [String: Any],
                           let text = content["text"] as? String, !text.isEmpty {
                            replaySink?(kind, text)
                        }
                    case "agent_thought_chunk":
                        if let content = update["content"] as? [String: Any],
                           let text = content["text"] as? String, !text.isEmpty {
                            replaySink?(kind, text)
                            continuation?.yield(.thinkingDelta(text))
                        }
                    case "agent_message_chunk":
                        if let content = update["content"] as? [String: Any],
                           let text = content["text"] as? String, !text.isEmpty {
                            replaySink?(kind, text)
                            continuation?.yield(.textDelta(text))
                        }
                    default:
                        break
                    }
                }
                continue
            }

            // 3. Matching response.
            if let respID = messageID, respID == targetID {
                return obj
            }
        }
    }

    private func markWorkerIdle(for key: String, updatedWorker: WarmWorker, incrementTurns: Bool) {
        var worker = updatedWorker
        worker.isBusy = false
        worker.lastUsedAt = Date()
        if incrementTurns { worker.turnsCompleted += 1 }
        workers[key] = worker
        if shouldRecycle(worker) {
            evictWorker(for: key)
        }
    }

    private func shouldRecycle(_ worker: WarmWorker) -> Bool {
        !worker.process.isRunning
            || worker.turnsCompleted >= maxTurnsPerWorker
            || Date().timeIntervalSince(worker.lastUsedAt) >= maxIdleSeconds
    }

    private func evictWorker(for key: String) {
        guard let worker = workers.removeValue(forKey: key) else { return }
        worker.process.terminate()
    }

    private func scheduleIdleReaperIfNeeded() {
        idleReaperTask?.cancel()
        idleReaperTask = nil
        guard !workers.isEmpty else { return }
        let sleepNs = UInt64(max(30.0, maxIdleSeconds) * 1_000_000_000)
        idleReaperTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: sleepNs)
            guard let self, !Task.isCancelled else { return }
            await self.reapIdleWorkers()
        }
    }

    private func reapIdleWorkers() {
        let now = Date()
        for key in Array(workers.keys) {
            guard let w = workers[key], !w.isBusy else { continue }
            if !w.process.isRunning || now.timeIntervalSince(w.lastUsedAt) >= maxIdleSeconds {
                evictWorker(for: key)
            }
        }
        if !workers.isEmpty {
            scheduleIdleReaperIfNeeded()
        }
    }

    private static func composeSystemPrompt(_ prompt: String) -> String {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? closedWorldPreamble : "\(closedWorldPreamble)\n\n\(trimmed)"
    }

    private static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func parseUsage(from dict: [String: Any]?) -> AITokenUsage? {
        guard let dict else { return nil }
        return AITokenUsage(
            inputTokens: dict["inputTokens"] as? Int ?? 0,
            outputTokens: dict["outputTokens"] as? Int ?? 0
        )
    }

    private static func remainingSeconds(until deadline: ContinuousClock.Instant) -> TimeInterval {
        let now = ContinuousClock.now
        guard deadline > now else { return 0 }
        let d = deadline - now
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    private static func runOneShot(
        executablePath: String,
        arguments: [String],
        timeoutSeconds: TimeInterval
    ) async throws -> (stdout: String, stderr: String, exitCode: Int32) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: executablePath)
                proc.arguments = arguments

                var env = ProcessInfo.processInfo.environment
                let extraPaths = ["\(NSHomeDirectory())/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
                env["PATH"] = (extraPaths + [env["PATH"] ?? ""]).filter { !$0.isEmpty }.joined(separator: ":")
                proc.environment = env

                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe

                do {
                    try proc.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }

                let timeoutItem = DispatchWorkItem {
                    if proc.isRunning { proc.terminate() }
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutItem)

                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                timeoutItem.cancel()

                continuation.resume(returning: (
                    String(decoding: outData, as: UTF8.self),
                    String(decoding: errData, as: UTF8.self),
                    proc.terminationStatus
                ))
            }
        }
    }

    #endif
}
