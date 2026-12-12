import Foundation

// MARK: - Pure SSE Parsers (Unit-Testable Without Network)

public enum DirectAPISSEParser {
    public struct ParsedChunk: Equatable, Sendable {
        public var textDelta: String?
        public var thinkingDelta: String?
        public var isDone: Bool

        public init(textDelta: String? = nil, thinkingDelta: String? = nil, isDone: Bool = false) {
            self.textDelta = textDelta
            self.thinkingDelta = thinkingDelta
            self.isDone = isDone
        }
    }

    public static func parseAnthropicDataLine(_ payload: String) -> ParsedChunk? {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else {
            return nil
        }

        switch type {
        case "content_block_delta":
            guard let delta = obj["delta"] as? [String: Any],
                  let deltaType = delta["type"] as? String else { return nil }
            if deltaType == "text_delta", let text = delta["text"] as? String, !text.isEmpty {
                return ParsedChunk(textDelta: text)
            }
            if deltaType == "thinking_delta", let thinking = delta["thinking"] as? String, !thinking.isEmpty {
                return ParsedChunk(thinkingDelta: thinking)
            }
            return nil
        case "message_stop":
            return ParsedChunk(isDone: true)
        default:
            return nil
        }
    }

    public static func parseOpenAIDataLine(_ payload: String) -> ParsedChunk? {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "[DONE]" {
            return ParsedChunk(isDone: true)
        }
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let first = choices.first else {
            return nil
        }
        if let delta = first["delta"] as? [String: Any] {
            let text = delta["content"] as? String
            let reasoning = (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String)
            if (text?.isEmpty == false) || (reasoning?.isEmpty == false) {
                return ParsedChunk(textDelta: text, thinkingDelta: reasoning)
            }
        }
        if let finish = first["finish_reason"] as? String, !finish.isEmpty {
            return ParsedChunk(isDone: true)
        }
        return nil
    }

    public static func parseGeminiDataLine(_ payload: String) -> ParsedChunk? {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = obj["candidates"] as? [[String: Any]],
              let first = candidates.first,
              let content = first["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            return nil
        }
        var textAcc = ""
        var thinkAcc = ""
        for part in parts {
            guard let text = part["text"] as? String, !text.isEmpty else { continue }
            if part["thought"] as? Bool == true {
                thinkAcc += text
            } else {
                textAcc += text
            }
        }
        let finished = (first["finishReason"] as? String) != nil
        if textAcc.isEmpty && thinkAcc.isEmpty && !finished { return nil }
        return ParsedChunk(
            textDelta: textAcc.isEmpty ? nil : textAcc,
            thinkingDelta: thinkAcc.isEmpty ? nil : thinkAcc,
            isDone: finished
        )
    }
}

// MARK: - DirectAPIProvider (Anthropic, OpenAI / Compatible, Google Gemini)

public actor DirectAPIProvider: AIStreamingBackend {
    private let session: URLSession
    private var activeTasks: [UUID: Task<Void, Never>] = [:]

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func healthCheck(settings: AIProviderSettings, apiKey: String?) async -> AIProviderHealth {
        let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isLocalOllama = settings.providerKind == .openAICompatibleAPI &&
            (settings.resolvedBaseURL.contains("127.0.0.1") || settings.resolvedBaseURL.contains("localhost"))

        if key.isEmpty && !isLocalOllama {
            return AIProviderHealth(
                provider: settings.providerKind,
                status: .unconfigured,
                availableModels: settings.providerKind.suggestedModels,
                diagnosticMessage: "Enter an API key in Settings → AI Assistant."
            )
        }
        return AIProviderHealth(
            provider: settings.providerKind,
            status: .healthy,
            availableModels: settings.providerKind.suggestedModels,
            diagnosticMessage: isLocalOllama ? "Local OpenAI-compatible endpoint configured" : "API key saved in Keychain"
        )
    }

    public nonisolated func streamTurn(_ request: AITurnRequest) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await self.executeStreamingRequest(request, continuation: continuation)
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
        }
    }

    public func cancel(turnID: UUID) async {
        activeTasks.removeValue(forKey: turnID)?.cancel()
    }

    public func shutdown() async {
        for (_, task) in activeTasks { task.cancel() }
        activeTasks.removeAll()
    }

    private func registerTask(_ task: Task<Void, Never>, for turnID: UUID) {
        activeTasks[turnID] = task
    }

    private func executeStreamingRequest(
        _ request: AITurnRequest,
        continuation: AsyncThrowingStream<AIStreamEvent, Error>.Continuation
    ) async {
        defer { activeTasks.removeValue(forKey: request.turnID) }

        do {
            let urlRequest = try Self.buildURLRequest(for: request)
            continuation.yield(.sessionInitialized(sessionID: request.conversationKey, model: request.settings.resolvedModelID))

            let (bytes, response) = try await session.bytes(for: urlRequest)
            guard let http = response as? HTTPURLResponse else {
                throw AIProviderError.protocolError("Invalid HTTP response.")
            }

            if !(200...299).contains(http.statusCode) {
                var body = ""
                for try await line in bytes.lines {
                    body += line + "\n"
                    if body.count > 1200 { break }
                }
                throw AIProviderError.httpError(
                    statusCode: http.statusCode,
                    message: body.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }

            for try await rawLine in bytes.lines {
                if Task.isCancelled { throw AIProviderError.cancelled }
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard line.hasPrefix("data:") else { continue }
                let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)

                let chunk: DirectAPISSEParser.ParsedChunk?
                switch request.settings.providerKind {
                case .anthropicAPI:
                    chunk = DirectAPISSEParser.parseAnthropicDataLine(payload)
                case .openAICompatibleAPI:
                    chunk = DirectAPISSEParser.parseOpenAIDataLine(payload)
                case .geminiAPI:
                    chunk = DirectAPISSEParser.parseGeminiDataLine(payload)
                case .antigravityACP, .claudeCodeCLI, .codexCLI:
                    chunk = nil
                }

                if let chunk {
                    if let think = chunk.thinkingDelta, !think.isEmpty {
                        continuation.yield(.thinkingDelta(think))
                    }
                    if let text = chunk.textDelta, !text.isEmpty {
                        continuation.yield(.textDelta(text))
                    }
                    if chunk.isDone {
                        break
                    }
                }
            }

            continuation.yield(.completed(usage: nil))
            continuation.finish()
        } catch is CancellationError {
            continuation.finish(throwing: AIProviderError.cancelled)
        } catch {
            continuation.finish(throwing: error)
        }
    }

    // MARK: - Request Builders

    public static func buildURLRequest(for request: AITurnRequest) throws -> URLRequest {
        let kind = request.settings.providerKind
        let apiKey = request.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let baseURL = request.settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let model = request.settings.resolvedModelID
        let images = request.settings.includeDiagramImage ? Array(request.imageAttachments.prefix(3)) : []

        switch kind {
        case .anthropicAPI:
            guard !apiKey.isEmpty else { throw AIProviderError.missingAPIKey(.anthropicAPI) }
            guard let url = URL(string: "\(baseURL)/v1/messages") else {
                throw AIProviderError.invalidEndpoint("\(baseURL)/v1/messages")
            }
            var req = URLRequest(url: url, timeoutInterval: request.timeoutSeconds)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

            var messages: [[String: Any]] = request.history.suffix(16).map { msg in
                ["role": msg.role == .user ? "user" : "assistant", "content": msg.content]
            }
            var userBlocks: [[String: Any]] = []
            for img in images {
                userBlocks.append([
                    "type": "image",
                    "source": [
                        "type": "base64",
                        "media_type": img.mimeType,
                        "data": img.data.base64EncodedString()
                    ]
                ])
            }
            userBlocks.append(["type": "text", "text": request.userPrompt])
            messages.append(["role": "user", "content": userBlocks])

            let body: [String: Any] = [
                "model": model,
                "max_tokens": 4096,
                "stream": true,
                "system": request.systemPrompt,
                "messages": messages
            ]
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            return req

        case .openAICompatibleAPI:
            let isLocal = baseURL.contains("127.0.0.1") || baseURL.contains("localhost")
            if apiKey.isEmpty && !isLocal {
                throw AIProviderError.missingAPIKey(.openAICompatibleAPI)
            }
            let endpoint = baseURL.hasSuffix("/chat/completions") ? baseURL : "\(baseURL)/chat/completions"
            guard let url = URL(string: endpoint) else {
                throw AIProviderError.invalidEndpoint(endpoint)
            }
            var req = URLRequest(url: url, timeoutInterval: request.timeoutSeconds)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !apiKey.isEmpty {
                req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }

            var messages: [[String: Any]] = [
                ["role": "system", "content": request.systemPrompt]
            ]
            for msg in request.history.suffix(16) {
                messages.append(["role": msg.role == .user ? "user" : "assistant", "content": msg.content])
            }
            if images.isEmpty {
                messages.append(["role": "user", "content": request.userPrompt])
            } else {
                var contentParts: [[String: Any]] = [["type": "text", "text": request.userPrompt]]
                for img in images {
                    contentParts.append([
                        "type": "image_url",
                        "image_url": ["url": "data:\(img.mimeType);base64,\(img.data.base64EncodedString())"]
                    ])
                }
                messages.append(["role": "user", "content": contentParts])
            }

            let body: [String: Any] = [
                "model": model,
                "stream": true,
                "messages": messages
            ]
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            return req

        case .geminiAPI:
            guard !apiKey.isEmpty else { throw AIProviderError.missingAPIKey(.geminiAPI) }
            let endpoint = "\(baseURL)/v1beta/models/\(model):streamGenerateContent?alt=sse"
            guard let url = URL(string: endpoint) else {
                throw AIProviderError.invalidEndpoint(endpoint)
            }
            var req = URLRequest(url: url, timeoutInterval: request.timeoutSeconds)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")

            var contents: [[String: Any]] = request.history.suffix(16).map { msg in
                [
                    "role": msg.role == .user ? "user" : "model",
                    "parts": [["text": msg.content]]
                ]
            }
            var userParts: [[String: Any]] = [["text": request.userPrompt]]
            for img in images {
                userParts.append([
                    "inline_data": [
                        "mime_type": img.mimeType,
                        "data": img.data.base64EncodedString()
                    ]
                ])
            }
            contents.append(["role": "user", "parts": userParts])

            let body: [String: Any] = [
                "system_instruction": ["parts": [["text": request.systemPrompt]]],
                "contents": contents
            ]
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            return req

        case .antigravityACP, .claudeCodeCLI, .codexCLI:
            throw AIProviderError.protocolError("DirectAPIProvider does not handle CLI coding-agent requests.")
        }
    }
}
