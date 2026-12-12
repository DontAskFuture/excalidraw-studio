import Foundation
import os

// MARK: - Pure Claude Code JSONL & Stream Parsers (Cross-Platform & Unit Testable)

public enum ClaudeCodeParser {
    /// Encodes a working directory path using Claude Code's `~/.claude/projects/<encoded>` convention
    /// (replacing `/` and non-alphanumeric characters with `-`).
    public static func encodeProjectDirectoryName(_ path: String) -> String {
        let allowed = CharacterSet.alphanumerics
        return String(path.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
    }

    /// Builds Claude Code's verified stdin NDJSON envelope:
    /// `{"type":"user","message":{"role":"user","content":...}}`
    public static func buildStdinEnvelope(
        text: String,
        imageAttachments: [AIImageAttachment] = []
    ) throws -> Data {
        let contentValue: Any
        if imageAttachments.isEmpty {
            contentValue = text
        } else {
            var blocks: [[String: Any]] = []
            for img in imageAttachments.prefix(3) {
                blocks.append([
                    "type": "image",
                    "source": [
                        "type": "base64",
                        "media_type": img.mimeType,
                        "data": img.data.base64EncodedString()
                    ]
                ])
            }
            blocks.append(["type": "text", "text": text])
            contentValue = blocks
        }
        let envelope: [String: Any] = [
            "type": "user",
            "message": [
                "role": "user",
                "content": contentValue
            ]
        ]
        var data = try JSONSerialization.data(withJSONObject: envelope, options: [.withoutEscapingSlashes])
        data.append(0x0A)
        return data
    }

    /// Parses Claude Code's native session transcript (`~/.claude/projects/<encoded>/<session-id>.jsonl`)
    /// directly into `[AIChatMessage]` without duplicating message storage in Excalidraw Studio.
    public static func parseSessionJSONL(
        _ rawJSONL: String,
        sidecar: AIConversationSidecar = AIConversationSidecar()
    ) -> [AIChatMessage] {
        var messages: [AIChatMessage] = []
        var userTurnIndex = 0
        var assistantTurnIndex = 0
        let isoWithFrac = ISO8601DateFormatter()
        isoWithFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()
        isoPlain.formatOptions = [.withInternetDateTime]

        for rawLine in rawJSONL.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty,
                  let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String else {
                continue
            }
            if (obj["isSidechain"] as? Bool) == true || (obj["isMeta"] as? Bool) == true {
                continue
            }

            let ts: TimeInterval = {
                if let tsStr = obj["timestamp"] as? String,
                   let date = isoWithFrac.date(from: tsStr) ?? isoPlain.date(from: tsStr) {
                    return date.timeIntervalSince1970
                }
                return Date().timeIntervalSince1970
            }()

            guard let msgObj = obj["message"] as? [String: Any] else { continue }

            if type == "user" {
                let text = extractText(fromContent: msgObj["content"]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let displayUser = AntigravityACPParser.stripContextWrapperFromUserPrompt(text)
                let quotes = sidecar.quotesByUserTurn[userTurnIndex] ?? []
                let id = (obj["uuid"] as? String) ?? "claude-u-\(userTurnIndex)"
                messages.append(AIChatMessage(
                    id: id,
                    role: .user,
                    content: displayUser,
                    quotes: quotes,
                    createdAt: ts
                ))
                userTurnIndex += 1
            } else if type == "assistant" {
                if (obj["isApiErrorMessage"] as? Bool) == true { continue }
                let (text, thinking) = extractAssistantTextAndThinking(fromContent: msgObj["content"])
                let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
                let trimmedThinking = thinking.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedText.isEmpty || !trimmedThinking.isEmpty else { continue }

                let parsed = CanvasProposalEngine.parseAssistantResponse(trimmedText)
                let savedStatuses = sidecar.proposalStatusesByAssistantTurn[assistantTurnIndex] ?? [:]
                let hydratedProposals: [CanvasEditProposal] = parsed.proposals.map { prop in
                    var copy = prop
                    if let saved = savedStatuses[prop.title] {
                        copy.status = saved
                    }
                    return copy
                }
                let model = msgObj["model"] as? String
                let id = (obj["uuid"] as? String) ?? "claude-a-\(assistantTurnIndex)"
                messages.append(AIChatMessage(
                    id: id,
                    role: .assistant,
                    content: parsed.displayText.isEmpty ? trimmedText : parsed.displayText,
                    thinking: trimmedThinking.isEmpty ? nil : trimmedThinking,
                    proposals: hydratedProposals,
                    providerKind: .claudeCodeCLI,
                    modelID: model,
                    createdAt: ts
                ))
                assistantTurnIndex += 1
            }
        }
        return messages
    }

    /// Scans a Claude Code `~/.claude/projects` directory (without spawning a subprocess) to build
    /// `[ExternalSessionSummary]` sorted newest-first.
    public static func scanSessions(in projectsRoot: URL) -> [ExternalSessionSummary] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: projectsRoot.path),
              let projectDirs = try? fm.contentsOfDirectory(
                  at: projectsRoot,
                  includingPropertiesForKeys: [.isDirectoryKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return []
        }

        var results: [ExternalSessionSummary] = []
        for dir in projectDirs {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  let files = try? fm.contentsOfDirectory(
                      at: dir,
                      includingPropertiesForKeys: [.contentModificationDateKey],
                      options: [.skipsHiddenFiles]
                  ) else {
                continue
            }

            for fileURL in files where fileURL.pathExtension == "jsonl" {
                let sid = fileURL.deletingPathExtension().lastPathComponent
                guard !sid.isEmpty else { continue }
                let mtime = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?
                    .timeIntervalSince1970
                let (cwd, firstPrompt) = peekMetadata(in: fileURL)
                let rawTitle = firstPrompt.map { AntigravityACPParser.stripContextWrapperFromUserPrompt($0) } ?? ""
                let cleanedTitle = rawTitle
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let title = cleanedTitle.isEmpty ? "Claude Session \(sid.prefix(8))" : String(cleanedTitle.prefix(80))
                results.append(ExternalSessionSummary(
                    sessionID: sid,
                    provider: .claudeCodeCLI,
                    title: title,
                    cwd: cwd,
                    updatedAt: mtime
                ))
            }
        }
        return results.sorted { ($0.updatedAt ?? 0) > ($1.updatedAt ?? 0) }
    }

    /// Locates `<sessionID>.jsonl` under `~/.claude/projects/` (checking `encoded(cwd)` first for O(1) lookup).
    public static func findSessionFile(
        sessionID: String,
        preferredCwd: String? = nil,
        in projectsRoot: URL
    ) -> URL? {
        let fm = FileManager.default
        let fileName = "\(sessionID).jsonl"
        if let preferredCwd, !preferredCwd.isEmpty {
            let encoded = encodeProjectDirectoryName(preferredCwd)
            let direct = projectsRoot
                .appendingPathComponent(encoded, isDirectory: true)
                .appendingPathComponent(fileName, isDirectory: false)
            if fm.fileExists(atPath: direct.path) {
                return direct
            }
        }
        guard let dirs = try? fm.contentsOfDirectory(at: projectsRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return nil
        }
        for dir in dirs {
            let candidate = dir.appendingPathComponent(fileName, isDirectory: false)
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    private static func peekMetadata(in fileURL: URL) -> (cwd: String?, firstPrompt: String?) {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return (nil, nil) }
        defer { try? handle.close() }
        guard let chunk = try? handle.read(upToCount: 48 * 1024), !chunk.isEmpty else { return (nil, nil) }
        let text = String(decoding: chunk, as: UTF8.self)
        var cwd: String?
        var firstPrompt: String?

        for rawLine in text.split(whereSeparator: \.isNewline) {
            guard let data = String(rawLine).data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if cwd == nil, let foundCwd = obj["cwd"] as? String, !foundCwd.isEmpty {
                cwd = foundCwd
            }
            if firstPrompt == nil,
               (obj["type"] as? String) == "user",
               (obj["isSidechain"] as? Bool) != true,
               (obj["isMeta"] as? Bool) != true,
               let msg = obj["message"] as? [String: Any] {
                let extracted = extractText(fromContent: msg["content"]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !extracted.isEmpty {
                    firstPrompt = extracted
                }
            }
            if cwd != nil && firstPrompt != nil { break }
        }
        return (cwd, firstPrompt)
    }

    private static func extractText(fromContent content: Any?) -> String {
        if let str = content as? String { return str }
        if let blocks = content as? [[String: Any]] {
            return blocks.compactMap { block -> String? in
                guard (block["type"] as? String) == "text" else { return nil }
                return block["text"] as? String
            }.joined(separator: "\n")
        }
        return ""
    }

    private static func extractAssistantTextAndThinking(fromContent content: Any?) -> (text: String, thinking: String) {
        if let str = content as? String { return (str, "") }
        guard let blocks = content as? [[String: Any]] else { return ("", "") }
        var textParts: [String] = []
        var thinkingParts: [String] = []
        for block in blocks {
            guard let blockType = block["type"] as? String else { continue }
            if blockType == "text", let t = block["text"] as? String, !t.isEmpty {
                textParts.append(t)
            } else if blockType == "thinking", let th = block["thinking"] as? String, !th.isEmpty {
                thinkingParts.append(th)
            }
        }
        return (textParts.joined(separator: "\n"), thinkingParts.joined(separator: "\n"))
    }
}

// MARK: - ClaudeCodeProvider (macOS CLI + Native ~/.claude/projects JSONL Session Linking)

/// Native Claude Code CLI provider (`claude`).
/// Streams turns via `claude -p --input-format stream-json --output-format stream-json --include-partial-messages --verbose --tools ""`
/// with native session persistence (`--resume <sessionId>` on follow-up turns) and reads/lists conversation history
/// straight from `~/.claude/projects/<encoded-cwd>/<session-id>.jsonl` with zero duplicate transcripts.
public actor ClaudeCodeProvider: AIStreamingBackend {
    private let projectsRootURL: URL

    #if os(macOS)
    private var activeProcesses: [UUID: Process] = [:]
    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    #endif

    public init(projectsRootURL: URL? = nil) {
        self.projectsRootURL = projectsRootURL ?? URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".claude/projects", isDirectory: true)
    }

    public static func resolveBinaryPath(customPath: String = "") -> String? {
        #if os(macOS)
        let fm = FileManager.default
        let trimmed = customPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, fm.isExecutableFile(atPath: trimmed) {
            return trimmed
        }
        let candidates = [
            "\(NSHomeDirectory())/.local/bin/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
            "/usr/bin/claude"
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for dir in envPath.split(separator: ":") {
                let full = "\(dir)/claude"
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

    // MARK: - Health Check (`claude auth status --json`)

    public func healthCheck(settings: AIProviderSettings, apiKey: String?) async -> AIProviderHealth {
        #if os(macOS)
        guard let binaryPath = Self.resolveBinaryPath(customPath: settings.customBinaryPath) else {
            return AIProviderHealth(
                provider: .claudeCodeCLI,
                status: .unavailable,
                availableModels: AIProviderKind.claudeCodeCLI.suggestedModels,
                diagnosticMessage: "Install Claude Code CLI (`claude`) or set a custom binary path."
            )
        }

        do {
            let out = try await Self.runOneShot(executablePath: binaryPath, arguments: ["auth", "status", "--json"], timeoutSeconds: 6.0)
            if let data = out.stdout.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let loggedIn = obj["loggedIn"] as? Bool {
                if loggedIn {
                    let who = (obj["email"] as? String) ?? (obj["subscriptionType"] as? String) ?? "signed in"
                    return AIProviderHealth(
                        provider: .claudeCodeCLI,
                        status: .healthy,
                        binaryPath: binaryPath,
                        availableModels: AIProviderKind.claudeCodeCLI.suggestedModels,
                        diagnosticMessage: "Connected (\(who))"
                    )
                } else {
                    return AIProviderHealth(
                        provider: .claudeCodeCLI,
                        status: .unauthenticated,
                        binaryPath: binaryPath,
                        availableModels: AIProviderKind.claudeCodeCLI.suggestedModels,
                        diagnosticMessage: "Run `claude auth login` in Terminal to sign in."
                    )
                }
            }
            if out.exitCode == 0 {
                return AIProviderHealth(
                    provider: .claudeCodeCLI,
                    status: .healthy,
                    binaryPath: binaryPath,
                    availableModels: AIProviderKind.claudeCodeCLI.suggestedModels,
                    diagnosticMessage: "Claude Code CLI available"
                )
            }
            return AIProviderHealth(
                provider: .claudeCodeCLI,
                status: .unavailable,
                binaryPath: binaryPath,
                availableModels: AIProviderKind.claudeCodeCLI.suggestedModels,
                diagnosticMessage: out.stderr.isEmpty ? "claude auth status exited \(out.exitCode)" : String(out.stderr.prefix(180))
            )
        } catch {
            return AIProviderHealth(
                provider: .claudeCodeCLI,
                status: .unavailable,
                binaryPath: binaryPath,
                availableModels: AIProviderKind.claudeCodeCLI.suggestedModels,
                diagnosticMessage: error.localizedDescription
            )
        }
        #else
        return AIProviderHealth(
            provider: .claudeCodeCLI,
            status: .unavailable,
            diagnosticMessage: "Claude Code CLI (`claude`) is only available on macOS."
        )
        #endif
    }

    // MARK: - Native Session Discovery & History Replay (Zero Duplicate Storage)

    public func listSessions() -> [ExternalSessionSummary] {
        ClaudeCodeParser.scanSessions(in: projectsRootURL)
    }

    public func loadSessionHistory(
        sessionID: String,
        preferredCwd: String? = nil,
        sidecar: AIConversationSidecar = AIConversationSidecar()
    ) throws -> [AIChatMessage] {
        guard let url = ClaudeCodeParser.findSessionFile(
            sessionID: sessionID,
            preferredCwd: preferredCwd,
            in: projectsRootURL
        ) else {
            throw AIProviderError.protocolError("Claude Code session file '\(sessionID).jsonl' not found in ~/.claude/projects.")
        }
        let raw = try String(contentsOf: url, encoding: .utf8)
        return ClaudeCodeParser.parseSessionJSONL(raw, sidecar: sidecar)
    }

    // MARK: - Streaming Turn

    public nonisolated func streamTurn(_ request: AITurnRequest) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            #if os(macOS)
            let task = Task {
                await self.executeTurn(request, continuation: continuation)
            }
            Task {
                await self.registerTask(task, for: request.turnID)
            }
            continuation.onTermination = { _ in
                task.cancel()
                Task {
                    await self.cancel(turnID: request.turnID)
                }
            }
            #else
            continuation.finish(throwing: AIProviderError.unsupportedOnPlatform(.claudeCodeCLI))
            #endif
        }
    }

    public func cancel(turnID: UUID) async {
        #if os(macOS)
        activeTasks.removeValue(forKey: turnID)?.cancel()
        if let proc = activeProcesses.removeValue(forKey: turnID), proc.isRunning {
            proc.terminate()
        }
        #endif
    }

    public func shutdown() async {
        #if os(macOS)
        for (_, task) in activeTasks { task.cancel() }
        activeTasks.removeAll()
        for (_, proc) in activeProcesses where proc.isRunning {
            proc.terminate()
        }
        activeProcesses.removeAll()
        #endif
    }

    #if os(macOS)

    private func registerTask(_ task: Task<Void, Never>, for turnID: UUID) {
        activeTasks[turnID] = task
    }

    private func registerProcess(_ proc: Process, for turnID: UUID) {
        activeProcesses[turnID] = proc
    }

    private func clearTurn(_ turnID: UUID) {
        activeTasks.removeValue(forKey: turnID)
        activeProcesses.removeValue(forKey: turnID)
    }

    private func executeTurn(
        _ request: AITurnRequest,
        continuation: AsyncThrowingStream<AIStreamEvent, Error>.Continuation
    ) async {
        defer { clearTurn(request.turnID) }

        guard let binaryPath = Self.resolveBinaryPath(customPath: request.settings.customBinaryPath) else {
            continuation.finish(throwing: AIProviderError.binaryNotFound("claude"))
            return
        }

        // Keep session persistence ENABLED (omit `--no-session-persistence`) so Claude Code stores
        // the native JSONL transcript under `~/.claude/projects/<encoded-cwd>/<session-id>.jsonl`!
        var args = [
            "-p",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--include-partial-messages",
            "--verbose",
            "--tools", "",
            "--strict-mcp-config",
            "--disable-slash-commands",
            "--model", request.settings.resolvedModelID,
            "--effort", Self.claudeEffort(request.settings.reasoningEffort)
        ]

        let isResuming = !(request.resumeSessionID?.isEmpty ?? true)
        if let resumeID = request.resumeSessionID, !resumeID.isEmpty {
            args += ["--resume", resumeID]
        } else if !request.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args += ["--append-system-prompt", request.systemPrompt]
        }

        let cwdURL: URL
        if let wd = request.workingDirectory, !wd.isEmpty {
            cwdURL = URL(fileURLWithPath: wd, isDirectory: true)
            try? FileManager.default.createDirectory(at: cwdURL, withIntermediateDirectories: true)
        } else {
            cwdURL = FileManager.default.temporaryDirectory
        }

        let promptText: String
        if isResuming && !request.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            promptText = """
            ## Updated Diagram & Project Context
            \(request.systemPrompt)

            \(request.userPrompt)
            """
        } else {
            promptText = request.userPrompt
        }

        let images = request.settings.includeDiagramImage ? request.imageAttachments : []
        let stdinPayload: Data
        do {
            stdinPayload = try ClaudeCodeParser.buildStdinEnvelope(text: promptText, imageAttachments: images)
        } catch {
            continuation.finish(throwing: error)
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binaryPath)
        proc.arguments = args
        proc.currentDirectoryURL = cwdURL

        var env = ProcessInfo.processInfo.environment
        let extraPaths = ["\(NSHomeDirectory())/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        env["PATH"] = (extraPaths + [env["PATH"] ?? ""]).filter { !$0.isEmpty }.joined(separator: ":")
        proc.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let stderrBox = OSAllocatedUnfairLock(initialState: Data())
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            stderrBox.withLock { buf in
                buf.append(chunk)
                if buf.count > 8192 {
                    buf.removeFirst(buf.count - 8192)
                }
            }
        }

        do {
            try proc.run()
            registerProcess(proc, for: request.turnID)
            try inPipe.fileHandleForWriting.write(contentsOf: stdinPayload)
            try? inPipe.fileHandleForWriting.close()
        } catch {
            errPipe.fileHandleForReading.readabilityHandler = nil
            continuation.finish(throwing: error)
            return
        }

        defer {
            errPipe.fileHandleForReading.readabilityHandler = nil
            if proc.isRunning { proc.terminate() }
        }

        var emittedTextDelta = false
        var fallbackAssistantText = ""
        var capturedErrorCode: String?
        var capturedErrorMessage: String?

        do {
            for try await rawLine in outPipe.fileHandleForReading.bytes.lines {
                if Task.isCancelled { throw AIProviderError.cancelled }
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty,
                      let data = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let frameType = obj["type"] as? String else {
                    continue
                }

                switch frameType {
                case "system":
                    if (obj["subtype"] as? String) == "init",
                       let sid = obj["session_id"] as? String, !sid.isEmpty {
                        let model = (obj["model"] as? String) ?? request.settings.resolvedModelID
                        continuation.yield(.sessionInitialized(sessionID: sid, model: model))
                    }

                case "stream_event":
                    if let event = obj["event"] as? [String: Any],
                       (event["type"] as? String) == "content_block_delta",
                       let delta = event["delta"] as? [String: Any],
                       let deltaType = delta["type"] as? String {
                        if deltaType == "text_delta", let text = delta["text"] as? String, !text.isEmpty {
                            emittedTextDelta = true
                            continuation.yield(.textDelta(text))
                        } else if deltaType == "thinking_delta", let th = delta["thinking"] as? String, !th.isEmpty {
                            continuation.yield(.thinkingDelta(th))
                        }
                    }

                case "assistant":
                    if let err = obj["error"] as? String, !err.isEmpty {
                        capturedErrorCode = err
                    }
                    let isAPIErr = (obj["is_api_error_message"] as? Bool) == true
                    if let msg = obj["message"] as? [String: Any],
                       let blocks = msg["content"] as? [[String: Any]] {
                        let text = blocks.compactMap { b -> String? in
                            guard (b["type"] as? String) == "text" else { return nil }
                            return b["text"] as? String
                        }.joined()
                        if isAPIErr || capturedErrorCode != nil {
                            if !text.isEmpty { capturedErrorMessage = text }
                        } else if !text.isEmpty {
                            fallbackAssistantText = text
                        }
                    }

                case "result":
                    let isError = (obj["is_error"] as? Bool) == true
                    let subtype = obj["subtype"] as? String ?? ""
                    let resultText = obj["result"] as? String
                    if let sid = obj["session_id"] as? String, !sid.isEmpty {
                        continuation.yield(.sessionInitialized(sessionID: sid, model: request.settings.resolvedModelID))
                    }

                    if isError || capturedErrorCode != nil || (!subtype.isEmpty && subtype != "success") {
                        let combined = [resultText, capturedErrorMessage, capturedErrorCode]
                            .compactMap { $0 }
                            .filter { !$0.isEmpty }
                            .joined(separator: " | ")
                        throw AIProviderError.protocolError(combined.isEmpty ? "Claude Code turn failed (\(subtype))" : combined)
                    }

                    if !emittedTextDelta {
                        let fallback = (resultText?.isEmpty == false ? resultText! : fallbackAssistantText)
                        if !fallback.isEmpty {
                            continuation.yield(.textDelta(fallback))
                        }
                    }

                    let usageDict = obj["usage"] as? [String: Any]
                    let usage = usageDict.map {
                        AITokenUsage(
                            inputTokens: $0["input_tokens"] as? Int ?? 0,
                            outputTokens: $0["output_tokens"] as? Int ?? 0
                        )
                    }
                    continuation.yield(.completed(usage: usage))
                    continuation.finish()
                    return

                default:
                    continue
                }
            }

            proc.waitUntilExit()
            if proc.terminationStatus != 0 {
                let stderrText = String(decoding: stderrBox.withLock { $0 }, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                throw AIProviderError.protocolError(
                    stderrText.isEmpty ? "claude exited with status \(proc.terminationStatus)" : String(stderrText.prefix(280))
                )
            }
            if !emittedTextDelta && !fallbackAssistantText.isEmpty {
                continuation.yield(.textDelta(fallbackAssistantText))
            }
            continuation.yield(.completed(usage: nil))
            continuation.finish()
        } catch is CancellationError {
            continuation.finish(throwing: AIProviderError.cancelled)
        } catch {
            continuation.finish(throwing: error)
        }
    }

    private static func claudeEffort(_ effort: AIReasoningEffort) -> String {
        switch effort {
        case .low: return "low"
        case .medium: return "medium"
        case .high, .xhigh: return "high"
        }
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
