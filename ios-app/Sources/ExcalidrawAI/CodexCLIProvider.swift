import Foundation
import os

// MARK: - Pure Codex JSONL & Stream Parsers (Cross-Platform & Unit Testable)

public enum CodexCLIParser {
    public struct StreamEvent: Equatable, Sendable {
        public var threadID: String?
        public var textDelta: String?
        public var thinkingDelta: String?
        public var completedItemText: String?
        public var errorMessage: String?
        public var isTurnComplete: Bool
        public var usage: AITokenUsage?

        public init(
            threadID: String? = nil,
            textDelta: String? = nil,
            thinkingDelta: String? = nil,
            completedItemText: String? = nil,
            errorMessage: String? = nil,
            isTurnComplete: Bool = false,
            usage: AITokenUsage? = nil
        ) {
            self.threadID = threadID
            self.textDelta = textDelta
            self.thinkingDelta = thinkingDelta
            self.completedItemText = completedItemText
            self.errorMessage = errorMessage
            self.isTurnComplete = isTurnComplete
            self.usage = usage
        }
    }

    /// Parses a single JSONL line emitted by `codex exec --json` or `codex exec resume --json`.
    public static func parseExecJSONLine(_ rawLine: String) -> StreamEvent? {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else {
            return nil
        }

        switch type {
        case "thread.started", "thread/started":
            let tid = (obj["thread_id"] as? String)
                ?? (obj["threadId"] as? String)
                ?? ((obj["thread"] as? [String: Any])?["id"] as? String)
            return tid.map { StreamEvent(threadID: $0) }

        case "item/agentMessage/delta", "item.delta":
            let delta = (obj["delta"] as? String)
                ?? ((obj["delta"] as? [String: Any])?["text"] as? String)
                ?? (obj["text"] as? String)
            return (delta?.isEmpty == false) ? StreamEvent(textDelta: delta) : nil

        case "item/reasoning/delta", "item/reasoning/summaryTextDelta":
            let delta = (obj["delta"] as? String) ?? (obj["text"] as? String)
            return (delta?.isEmpty == false) ? StreamEvent(thinkingDelta: delta) : nil

        case "item.completed", "item/completed":
            guard let item = obj["item"] as? [String: Any],
                  let itemType = item["type"] as? String else { return nil }
            let lower = itemType.lowercased()
            if lower == "agent_message" || lower == "agentmessage" || lower == "message" {
                let text = (item["text"] as? String) ?? extractText(from: item["content"])
                return text.isEmpty ? nil : StreamEvent(completedItemText: text)
            }
            if lower == "reasoning" {
                let text = (item["text"] as? String) ?? extractText(from: item["summary"])
                return text.isEmpty ? nil : StreamEvent(thinkingDelta: text)
            }
            return nil

        case "turn.completed", "turn/completed":
            let usageObj = obj["usage"] as? [String: Any]
            let usage = usageObj.map {
                AITokenUsage(
                    inputTokens: $0["input_tokens"] as? Int ?? 0,
                    outputTokens: $0["output_tokens"] as? Int ?? 0
                )
            }
            return StreamEvent(isTurnComplete: true, usage: usage)

        case "error", "turn.failed":
            let msg = (obj["message"] as? String)
                ?? ((obj["error"] as? [String: Any])?["message"] as? String)
                ?? "Codex turn failed"
            return StreamEvent(errorMessage: msg)

        default:
            return nil
        }
    }

    /// Parses a Codex rollout JSONL file (`~/.codex/sessions/YYYY/MM/DD/rollout-*-<uuid>.jsonl`)
    /// natively into `[AIChatMessage]` without duplicating message storage in Excalidraw Studio.
    public static func parseRolloutJSONL(
        _ rawJSONL: String,
        sidecar: AIConversationSidecar = AIConversationSidecar()
    ) -> [AIChatMessage] {
        var messages: [AIChatMessage] = []
        var userTurnIndex = 0
        var assistantTurnIndex = 0
        var pendingReasoning = ""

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

            let ts: TimeInterval = {
                if let tsStr = obj["timestamp"] as? String,
                   let date = isoWithFrac.date(from: tsStr) ?? isoPlain.date(from: tsStr) {
                    return date.timeIntervalSince1970
                }
                return Date().timeIntervalSince1970
            }()

            guard type == "response_item",
                  let payload = obj["payload"] as? [String: Any],
                  let payloadType = payload["type"] as? String else {
                continue
            }

            if payloadType == "reasoning" {
                let summary = extractText(from: payload["summary"]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !summary.isEmpty {
                    pendingReasoning = pendingReasoning.isEmpty ? summary : "\(pendingReasoning)\n\(summary)"
                }
                continue
            }

            guard payloadType == "message",
                  let role = payload["role"] as? String else {
                continue
            }

            let rawText = extractText(from: payload["content"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawText.isEmpty else { continue }

            if role == "user" {
                let displayUser = AntigravityACPParser.stripContextWrapperFromUserPrompt(rawText)
                let quotes = sidecar.quotesByUserTurn[userTurnIndex] ?? []
                messages.append(AIChatMessage(
                    id: "codex-u-\(userTurnIndex)",
                    role: .user,
                    content: displayUser,
                    quotes: quotes,
                    createdAt: ts
                ))
                userTurnIndex += 1
            } else if role == "assistant" {
                let parsed = CanvasProposalEngine.parseAssistantResponse(rawText)
                let savedStatuses = sidecar.proposalStatusesByAssistantTurn[assistantTurnIndex] ?? [:]
                let hydratedProposals: [CanvasEditProposal] = parsed.proposals.map { prop in
                    var copy = prop
                    if let saved = savedStatuses[prop.title] {
                        copy.status = saved
                    }
                    return copy
                }
                let thinking = pendingReasoning.trimmingCharacters(in: .whitespacesAndNewlines)
                pendingReasoning = ""
                messages.append(AIChatMessage(
                    id: "codex-a-\(assistantTurnIndex)",
                    role: .assistant,
                    content: parsed.displayText.isEmpty ? rawText : parsed.displayText,
                    thinking: thinking.isEmpty ? nil : thinking,
                    proposals: hydratedProposals,
                    providerKind: .codexCLI,
                    createdAt: ts
                ))
                assistantTurnIndex += 1
            }
        }
        return messages
    }

    /// Scans `$CODEX_HOME` (`~/.codex`) for saved rollout sessions and optional `session_index.jsonl` titles
    /// without spawning a subprocess.
    public static func scanSessions(in codexHome: URL) -> [ExternalSessionSummary] {
        let fm = FileManager.default
        let sessionsDir = codexHome.appendingPathComponent("sessions", isDirectory: true)
        guard fm.fileExists(atPath: sessionsDir.path) else { return [] }

        let indexNames = loadSessionIndexTitles(in: codexHome)
        var results: [ExternalSessionSummary] = []

        if let enumerator = fm.enumerator(
            at: sessionsDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let fileURL as URL in enumerator {
                guard fileURL.pathExtension == "jsonl" else { continue }
                let mtime = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?
                    .timeIntervalSince1970
                let meta = peekRolloutMetadata(in: fileURL)
                let sid = meta.sessionID ?? extractSessionIDFromFilename(fileURL.deletingPathExtension().lastPathComponent)
                guard let sid, !sid.isEmpty else { continue }

                let preferredTitle = indexNames[sid]
                    ?? meta.firstPrompt.map { AntigravityACPParser.stripContextWrapperFromUserPrompt($0) }
                    ?? ""
                let cleaned = preferredTitle
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let title = cleaned.isEmpty ? "Codex Session \(sid.prefix(8))" : String(cleaned.prefix(80))

                results.append(ExternalSessionSummary(
                    sessionID: sid,
                    provider: .codexCLI,
                    title: title,
                    cwd: meta.cwd,
                    updatedAt: mtime
                ))
            }
        }
        return results.sorted { ($0.updatedAt ?? 0) > ($1.updatedAt ?? 0) }
    }

    /// Locates the rollout `.jsonl` file matching `sessionID` inside `$CODEX_HOME/sessions/`.
    public static func findRolloutFile(sessionID: String, in codexHome: URL) -> URL? {
        let fm = FileManager.default
        let sessionsDir = codexHome.appendingPathComponent("sessions", isDirectory: true)
        guard fm.fileExists(atPath: sessionsDir.path),
              let enumerator = fm.enumerator(at: sessionsDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return nil
        }

        var fallbackMatches: [URL] = []
        for case let fileURL as URL in enumerator {
            guard fileURL.pathExtension == "jsonl" else { continue }
            if fileURL.lastPathComponent.contains(sessionID) {
                return fileURL
            }
            fallbackMatches.append(fileURL)
        }
        // Fallback: inspect `session_meta.payload.id` if filename didn't contain the ID directly.
        for fileURL in fallbackMatches {
            if peekRolloutMetadata(in: fileURL).sessionID == sessionID {
                return fileURL
            }
        }
        return nil
    }

    private static func loadSessionIndexTitles(in codexHome: URL) -> [String: String] {
        let url = codexHome.appendingPathComponent("session_index.jsonl", isDirectory: false)
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var titles: [String: String] = [:]
        for line in raw.split(whereSeparator: \.isNewline) {
            guard let data = String(line).data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let id = (obj["id"] as? String) ?? (obj["session_id"] as? String) ?? (obj["thread_id"] as? String)
            let name = (obj["thread_name"] as? String) ?? (obj["title"] as? String) ?? (obj["name"] as? String)
            if let id, let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                titles[id] = name
            }
        }
        return titles
    }

    private static func peekRolloutMetadata(in fileURL: URL) -> (sessionID: String?, cwd: String?, firstPrompt: String?) {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return (nil, nil, nil) }
        defer { try? handle.close() }
        guard let chunk = try? handle.read(upToCount: 48 * 1024), !chunk.isEmpty else { return (nil, nil, nil) }
        let text = String(decoding: chunk, as: UTF8.self)
        var sid: String?
        var cwd: String?
        var firstPrompt: String?

        for rawLine in text.split(whereSeparator: \.isNewline) {
            guard let data = String(rawLine).data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String else { continue }
            if type == "session_meta", let payload = obj["payload"] as? [String: Any] {
                if sid == nil { sid = payload["id"] as? String }
                if cwd == nil { cwd = payload["cwd"] as? String }
            } else if type == "response_item",
                      firstPrompt == nil,
                      let payload = obj["payload"] as? [String: Any],
                      (payload["type"] as? String) == "message",
                      (payload["role"] as? String) == "user" {
                let extracted = extractText(from: payload["content"]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !extracted.isEmpty {
                    firstPrompt = extracted
                }
            }
            if sid != nil && firstPrompt != nil { break }
        }
        return (sid, cwd, firstPrompt)
    }

    private static func extractSessionIDFromFilename(_ stem: String) -> String? {
        // Matches `rollout-<timestamp>-<uuid>` -> returns trailing UUID if present, else full stem.
        let pattern = #"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"#
        if let range = stem.range(of: pattern, options: .regularExpression) {
            return String(stem[range])
        }
        return stem.isEmpty ? nil : stem
    }

    private static func extractText(from content: Any?) -> String {
        if let str = content as? String { return str }
        if let blocks = content as? [[String: Any]] {
            return blocks.compactMap { block -> String? in
                if let text = block["text"] as? String, !text.isEmpty {
                    return text
                }
                return nil
            }.joined(separator: "\n")
        }
        return ""
    }
}

// MARK: - CodexCLIProvider (macOS CLI + Native ~/.codex/sessions JSONL Session Linking)

/// Native OpenAI Codex CLI provider (`codex`).
/// Streams turns via `codex exec --json` (and `codex exec resume --json <sessionID>` on follow-ups)
/// with native rollout session persistence under `$CODEX_HOME/sessions/` (`~/.codex/sessions/`)
/// so Excalidraw Studio never duplicates conversation transcripts.
public actor CodexCLIProvider: AIStreamingBackend {
    private let codexHomeURL: URL

    #if os(macOS)
    private var activeProcesses: [UUID: Process] = [:]
    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    #endif

    public init(codexHomeURL: URL? = nil) {
        if let codexHomeURL {
            self.codexHomeURL = codexHomeURL
        } else if let envHome = ProcessInfo.processInfo.environment["CODEX_HOME"], !envHome.isEmpty {
            self.codexHomeURL = URL(fileURLWithPath: envHome, isDirectory: true)
        } else {
            self.codexHomeURL = URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent(".codex", isDirectory: true)
        }
    }

    public static func resolveBinaryPath(customPath: String = "") -> String? {
        #if os(macOS)
        let fm = FileManager.default
        let trimmed = customPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, fm.isExecutableFile(atPath: trimmed) {
            return trimmed
        }
        let candidates = [
            "/opt/homebrew/bin/codex",
            "\(NSHomeDirectory())/.local/bin/codex",
            "/usr/local/bin/codex",
            "/usr/bin/codex"
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for dir in envPath.split(separator: ":") {
                let full = "\(dir)/codex"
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

    // MARK: - Health Check

    public func healthCheck(settings: AIProviderSettings, apiKey: String?) async -> AIProviderHealth {
        #if os(macOS)
        guard let binaryPath = Self.resolveBinaryPath(customPath: settings.customBinaryPath) else {
            return AIProviderHealth(
                provider: .codexCLI,
                status: .unavailable,
                availableModels: AIProviderKind.codexCLI.suggestedModels,
                diagnosticMessage: "Install OpenAI Codex CLI (`npm i -g @openai/codex` or Homebrew) or set a custom binary path."
            )
        }

        do {
            let out = try await Self.runOneShot(executablePath: binaryPath, arguments: ["--version"], timeoutSeconds: 5.0)
            let ver = out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if out.exitCode == 0 {
                return AIProviderHealth(
                    provider: .codexCLI,
                    status: .healthy,
                    binaryPath: binaryPath,
                    availableModels: AIProviderKind.codexCLI.suggestedModels,
                    diagnosticMessage: ver.isEmpty ? "Codex CLI available" : "Connected (\(ver))"
                )
            }
            return AIProviderHealth(
                provider: .codexCLI,
                status: .unavailable,
                binaryPath: binaryPath,
                availableModels: AIProviderKind.codexCLI.suggestedModels,
                diagnosticMessage: out.stderr.isEmpty ? "codex exited with status \(out.exitCode)" : String(out.stderr.prefix(180))
            )
        } catch {
            return AIProviderHealth(
                provider: .codexCLI,
                status: .unavailable,
                binaryPath: binaryPath,
                availableModels: AIProviderKind.codexCLI.suggestedModels,
                diagnosticMessage: error.localizedDescription
            )
        }
        #else
        return AIProviderHealth(
            provider: .codexCLI,
            status: .unavailable,
            diagnosticMessage: "Codex CLI (`codex`) is only available on macOS."
        )
        #endif
    }

    // MARK: - Native Session Discovery & History Replay (Zero Duplicate Storage)

    public func listSessions() -> [ExternalSessionSummary] {
        CodexCLIParser.scanSessions(in: codexHomeURL)
    }

    public func loadSessionHistory(
        sessionID: String,
        sidecar: AIConversationSidecar = AIConversationSidecar()
    ) throws -> [AIChatMessage] {
        guard let url = CodexCLIParser.findRolloutFile(sessionID: sessionID, in: codexHomeURL) else {
            throw AIProviderError.protocolError("Codex rollout file for session '\(sessionID)' not found in \(codexHomeURL.path)/sessions.")
        }
        let raw = try String(contentsOf: url, encoding: .utf8)
        return CodexCLIParser.parseRolloutJSONL(raw, sidecar: sidecar)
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
            continuation.finish(throwing: AIProviderError.unsupportedOnPlatform(.codexCLI))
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
            continuation.finish(throwing: AIProviderError.binaryNotFound("codex"))
            return
        }

        // Write optional PNG diagram crops to temp files for `codex exec --image <path>`.
        var tempImageURLs: [URL] = []
        if request.settings.includeDiagramImage {
            for (idx, attachment) in request.imageAttachments.prefix(2).enumerated() {
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("excalidraw-codex-crop-\(request.turnID.uuidString)-\(idx).png")
                if (try? attachment.data.write(to: tmp, options: .atomic)) != nil {
                    tempImageURLs.append(tmp)
                }
            }
        }
        defer {
            for url in tempImageURLs { try? FileManager.default.removeItem(at: url) }
        }

        var args: [String]
        let isResuming = !(request.resumeSessionID?.isEmpty ?? true)
        if let resumeID = request.resumeSessionID, !resumeID.isEmpty {
            args = ["exec", "resume", "--json", "-m", request.settings.resolvedModelID]
            for imgURL in tempImageURLs {
                args += ["--image", imgURL.path]
            }
            args += [resumeID, "-"]
        } else {
            args = ["exec", "--json", "--sandbox", "read-only", "--skip-git-repo-check", "-m", request.settings.resolvedModelID]
            for imgURL in tempImageURLs {
                args += ["--image", imgURL.path]
            }
            args.append("-")
        }

        let cwdURL: URL
        if let wd = request.workingDirectory, !wd.isEmpty {
            cwdURL = URL(fileURLWithPath: wd, isDirectory: true)
            try? FileManager.default.createDirectory(at: cwdURL, withIntermediateDirectories: true)
        } else {
            cwdURL = FileManager.default.temporaryDirectory
        }

        let fullPrompt: String
        if !request.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let header = isResuming ? "## Updated Diagram & Project Context" : "## System & Diagram Context"
            fullPrompt = """
            \(header)
            \(request.systemPrompt)

            \(request.userPrompt)
            """
        } else {
            fullPrompt = request.userPrompt
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binaryPath)
        proc.arguments = args
        proc.currentDirectoryURL = cwdURL

        var env = ProcessInfo.processInfo.environment
        let extraPaths = ["/opt/homebrew/bin", "\(NSHomeDirectory())/.local/bin", "/usr/local/bin", "/usr/bin", "/bin"]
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
            try inPipe.fileHandleForWriting.write(contentsOf: Data(fullPrompt.utf8))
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

        var emittedAnyTextDelta = false
        var completedItemFallback = ""

        do {
            for try await rawLine in outPipe.fileHandleForReading.bytes.lines {
                if Task.isCancelled { throw AIProviderError.cancelled }
                guard let ev = CodexCLIParser.parseExecJSONLine(rawLine) else { continue }

                if let tid = ev.threadID, !tid.isEmpty {
                    continuation.yield(.sessionInitialized(sessionID: tid, model: request.settings.resolvedModelID))
                }
                if let err = ev.errorMessage {
                    throw AIProviderError.protocolError(err)
                }
                if let think = ev.thinkingDelta, !think.isEmpty {
                    continuation.yield(.thinkingDelta(think))
                }
                if let delta = ev.textDelta, !delta.isEmpty {
                    emittedAnyTextDelta = true
                    continuation.yield(.textDelta(delta))
                }
                if let completedText = ev.completedItemText, !completedText.isEmpty {
                    completedItemFallback = completedText
                }
                if ev.isTurnComplete {
                    if !emittedAnyTextDelta && !completedItemFallback.isEmpty {
                        continuation.yield(.textDelta(completedItemFallback))
                    }
                    continuation.yield(.completed(usage: ev.usage))
                    continuation.finish()
                    return
                }
            }

            proc.waitUntilExit()
            if proc.terminationStatus != 0 {
                let stderrText = String(decoding: stderrBox.withLock { $0 }, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                throw AIProviderError.protocolError(
                    stderrText.isEmpty ? "codex exited with status \(proc.terminationStatus)" : String(stderrText.prefix(280))
                )
            }
            if !emittedAnyTextDelta && !completedItemFallback.isEmpty {
                continuation.yield(.textDelta(completedItemFallback))
            }
            continuation.yield(.completed(usage: nil))
            continuation.finish()
        } catch is CancellationError {
            continuation.finish(throwing: AIProviderError.cancelled)
        } catch {
            continuation.finish(throwing: error)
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
                let extraPaths = ["/opt/homebrew/bin", "\(NSHomeDirectory())/.local/bin", "/usr/local/bin", "/usr/bin", "/bin"]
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
