import ExcalidrawSync
import Foundation

/// Atomic local & iCloud Drive persistence store for AI conversations, cropped diagram quote PNGs,
/// project & global `MEMORY.md`, scene summaries, and dreaming watermarks.
///
/// Layout inside `<rootURL>`:
/// ```text
/// <rootURL>/
///   memory/
///     GLOBAL_MEMORY.md
///     dream_state.json
///   projects/
///     <project-slug>/
///       ai/
///         MEMORY.md
///         scene_summaries.json
///         conversations/
///           index.json
///           <conversation-id>.json
///           crops/
///             <quote-id>.png
/// ```
public actor AIConversationStore {
    public nonisolated let rootURL: URL
    private let fileIO: CoordinatedFileIO
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(rootURL: URL, fileIO: CoordinatedFileIO = CoordinatedFileIO()) {
        self.rootURL = rootURL.standardizedFileURL
        self.fileIO = fileIO

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        self.encoder = enc
        self.decoder = JSONDecoder()
    }

    // MARK: - Paths

    public nonisolated func globalMemoryDirURL() -> URL {
        rootURL.appendingPathComponent("memory", isDirectory: true)
    }

    public nonisolated func globalMemoryFileURL() -> URL {
        globalMemoryDirURL().appendingPathComponent("GLOBAL_MEMORY.md", isDirectory: false)
    }

    public nonisolated func dreamStateFileURL() -> URL {
        globalMemoryDirURL().appendingPathComponent("dream_state.json", isDirectory: false)
    }

    public nonisolated func projectAIDirURL(project: String) -> URL {
        rootURL
            .appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent(Self.safePathComponent(project), isDirectory: true)
            .appendingPathComponent("ai", isDirectory: true)
    }

    public nonisolated func projectMemoryFileURL(project: String) -> URL {
        projectAIDirURL(project: project).appendingPathComponent("MEMORY.md", isDirectory: false)
    }

    public nonisolated func sceneSummariesFileURL(project: String) -> URL {
        projectAIDirURL(project: project).appendingPathComponent("scene_summaries.json", isDirectory: false)
    }

    public nonisolated func conversationsDirURL(project: String) -> URL {
        projectAIDirURL(project: project).appendingPathComponent("conversations", isDirectory: true)
    }

    public nonisolated func conversationIndexURL(project: String) -> URL {
        conversationsDirURL(project: project).appendingPathComponent("index.json", isDirectory: false)
    }

    public nonisolated func conversationFileURL(project: String, conversationID: String) -> URL {
        conversationsDirURL(project: project)
            .appendingPathComponent("\(Self.safePathComponent(conversationID)).json", isDirectory: false)
    }

    /// Lightweight sidecar storing ONLY Excalidraw quote geometry & proposal statuses (zero message text)
    /// for conversations backed natively by `agy` ACP sessions.
    public nonisolated func conversationSidecarURL(project: String, conversationID: String) -> URL {
        conversationsDirURL(project: project)
            .appendingPathComponent("\(Self.safePathComponent(conversationID)).meta.json", isDirectory: false)
    }

    public nonisolated func cropsDirURL(project: String) -> URL {
        conversationsDirURL(project: project).appendingPathComponent("crops", isDirectory: true)
    }

    public nonisolated func cropImageURL(project: String, relativePath: String) -> URL {
        let cleaned = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return conversationsDirURL(project: project).appendingPathComponent(cleaned, isDirectory: false)
    }

    // MARK: - Conversations CRUD

    public func listConversations(project: String) -> [AIConversationSummary] {
        let indexURL = conversationIndexURL(project: project)
        guard FileManager.default.fileExists(atPath: indexURL.path),
              let data = try? readData(at: indexURL),
              let summaries = try? decoder.decode([AIConversationSummary].self, from: data) else {
            return []
        }
        return Self.sortSummaries(summaries)
    }

    public func createConversation(
        project: String,
        primarySceneSlug: String? = nil,
        primarySceneName: String? = nil,
        title: String = "New Conversation"
    ) throws -> AIConversation {
        let now = Date().timeIntervalSince1970
        let summary = AIConversationSummary(
            id: UUID().uuidString.lowercased(),
            projectSlug: project,
            primarySceneSlug: primarySceneSlug,
            primarySceneName: primarySceneName,
            title: title,
            isTitleUserEdited: false,
            messageCount: 0,
            pinned: false,
            createdAt: now,
            updatedAt: now
        )
        let conversation = AIConversation(summary: summary, messages: [])
        try saveConversation(conversation)
        return conversation
    }

    public func linkExternalSession(
        project: String,
        external: ExternalSessionSummary,
        primarySceneSlug: String? = nil,
        primarySceneName: String? = nil
    ) throws -> AIConversationSummary {
        try ensureDir(conversationsDirURL(project: project))
        var summaries = listConversations(project: project)
        if let existing = summaries.first(where: { $0.linkedProvider == external.provider && $0.linkedSessionID == external.sessionID }) {
            return existing
        }

        let now = external.updatedAt ?? Date().timeIntervalSince1970
        let summary = AIConversationSummary(
            id: UUID().uuidString.lowercased(),
            projectSlug: project,
            primarySceneSlug: primarySceneSlug,
            primarySceneName: primarySceneName,
            title: external.title,
            isTitleUserEdited: false,
            messageCount: 0,
            pinned: false,
            linkedProvider: external.provider,
            linkedSessionID: external.sessionID,
            linkedWorkingDirectory: external.cwd,
            createdAt: now,
            updatedAt: now
        )
        summaries.append(summary)
        try writeJSON(Self.sortSummaries(summaries), to: conversationIndexURL(project: project))
        return summary
    }

    public func loadConversation(project: String, id: String) throws -> AIConversation {
        let url = conversationFileURL(project: project, conversationID: id)
        if FileManager.default.fileExists(atPath: url.path) {
            let data = try readData(at: url)
            return try decoder.decode(AIConversation.self, from: data)
        }
        // Externally-linked conversation (e.g. `agy` ACP) stores only its index pointer + optional sidecar.
        if let summary = listConversations(project: project).first(where: { $0.id == id }) {
            return AIConversation(summary: summary, messages: [])
        }
        throw WorkspaceError.notFound("Conversation '\(id)' not found in project '\(project)'")
    }

    public func loadSidecar(project: String, id: String) -> AIConversationSidecar {
        let url = conversationSidecarURL(project: project, conversationID: id)
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? readData(at: url),
              let decoded = try? decoder.decode(AIConversationSidecar.self, from: data) else {
            return AIConversationSidecar()
        }
        return decoded
    }

    public func saveConversation(_ conversation: AIConversation) throws {
        let project = conversation.summary.projectSlug
        try ensureDir(conversationsDirURL(project: project))

        var updated = conversation
        updated.summary.messageCount = conversation.messages.count
        if updated.summary.updatedAt < updated.summary.createdAt {
            updated.summary.updatedAt = Date().timeIntervalSince1970
        }

        let fm = FileManager.default
        let convURL = conversationFileURL(project: project, conversationID: updated.id)
        let sidecarURL = conversationSidecarURL(project: project, conversationID: updated.id)

        if updated.summary.isExternallyLinked {
            // Native `agy` conversation: NEVER persist duplicate `<conv-id>.json` message transcripts!
            if fm.fileExists(atPath: convURL.path) {
                try? fm.removeItem(at: convURL)
            }
            let sidecar = Self.extractSidecar(from: updated.messages)
            if sidecar.isEmpty {
                if fm.fileExists(atPath: sidecarURL.path) {
                    try? fm.removeItem(at: sidecarURL)
                }
            } else {
                try writeJSON(sidecar, to: sidecarURL)
            }
        } else {
            // Stateless Direct API Key conversation (or unsent draft): persist full JSON locally.
            try writeJSON(updated, to: convURL)
        }

        var summaries = listConversations(project: project)
        if let idx = summaries.firstIndex(where: { $0.id == updated.id }) {
            summaries[idx] = updated.summary
        } else {
            summaries.append(updated.summary)
        }
        try writeJSON(Self.sortSummaries(summaries), to: conversationIndexURL(project: project))
    }

    public func renameConversation(
        project: String,
        id: String,
        newTitle: String,
        userEdited: Bool
    ) throws -> AIConversationSummary? {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var summaries = listConversations(project: project)
        guard let idx = summaries.firstIndex(where: { $0.id == id }) else { return nil }
        if !userEdited && summaries[idx].isTitleUserEdited {
            return summaries[idx]
        }
        summaries[idx].title = trimmed
        if userEdited {
            summaries[idx].isTitleUserEdited = true
        }
        summaries[idx].updatedAt = Date().timeIntervalSince1970
        let updatedSummary = summaries[idx]
        try ensureDir(conversationsDirURL(project: project))
        try writeJSON(Self.sortSummaries(summaries), to: conversationIndexURL(project: project))

        let convURL = conversationFileURL(project: project, conversationID: id)
        if !updatedSummary.isExternallyLinked,
           FileManager.default.fileExists(atPath: convURL.path),
           var localConv = try? loadConversation(project: project, id: id) {
            localConv.summary = updatedSummary
            try writeJSON(localConv, to: convURL)
        }
        return updatedSummary
    }

    public func togglePinConversation(project: String, id: String) throws -> AIConversationSummary {
        var summaries = listConversations(project: project)
        guard let idx = summaries.firstIndex(where: { $0.id == id }) else {
            throw WorkspaceError.notFound("Conversation '\(id)' not found")
        }
        summaries[idx].pinned.toggle()
        let updatedSummary = summaries[idx]
        try ensureDir(conversationsDirURL(project: project))
        try writeJSON(Self.sortSummaries(summaries), to: conversationIndexURL(project: project))

        let convURL = conversationFileURL(project: project, conversationID: id)
        if !updatedSummary.isExternallyLinked,
           FileManager.default.fileExists(atPath: convURL.path),
           var localConv = try? loadConversation(project: project, id: id) {
            localConv.summary = updatedSummary
            try writeJSON(localConv, to: convURL)
        }
        return updatedSummary
    }

    public func deleteConversation(project: String, id: String) throws {
        let convURL = conversationFileURL(project: project, conversationID: id)
        let sidecarURL = conversationSidecarURL(project: project, conversationID: id)
        let fm = FileManager.default
        if fm.fileExists(atPath: convURL.path) {
            if let conv = try? loadConversation(project: project, id: id) {
                for message in conv.messages {
                    for quote in message.quotes {
                        if let rel = quote.cropImageRelPath {
                            let cropURL = cropImageURL(project: project, relativePath: rel)
                            try? fm.removeItem(at: cropURL)
                        }
                    }
                }
            }
            try? fm.removeItem(at: convURL)
        }
        if fm.fileExists(atPath: sidecarURL.path) {
            let sidecar = loadSidecar(project: project, id: id)
            for quotes in sidecar.quotesByUserTurn.values {
                for quote in quotes {
                    if let rel = quote.cropImageRelPath {
                        let cropURL = cropImageURL(project: project, relativePath: rel)
                        try? fm.removeItem(at: cropURL)
                    }
                }
            }
            try? fm.removeItem(at: sidecarURL)
        }

        var summaries = listConversations(project: project)
        summaries.removeAll { $0.id == id }
        try ensureDir(conversationsDirURL(project: project))
        try writeJSON(Self.sortSummaries(summaries), to: conversationIndexURL(project: project))
    }

    private static func extractSidecar(from messages: [AIChatMessage]) -> AIConversationSidecar {
        var quotesByUserTurn: [Int: [DiagramQuote]] = [:]
        var proposalStatusesByAssistantTurn: [Int: [String: ProposalStatus]] = [:]
        var userIdx = 0
        var assistantIdx = 0

        for msg in messages {
            switch msg.role {
            case .user:
                if !msg.quotes.isEmpty {
                    quotesByUserTurn[userIdx] = msg.quotes
                }
                userIdx += 1
            case .assistant:
                var statusMap: [String: ProposalStatus] = [:]
                for prop in msg.proposals where prop.status != .pending {
                    statusMap[prop.title] = prop.status
                }
                if !statusMap.isEmpty {
                    proposalStatusesByAssistantTurn[assistantIdx] = statusMap
                }
                assistantIdx += 1
            case .system:
                break
            }
        }
        return AIConversationSidecar(
            quotesByUserTurn: quotesByUserTurn,
            proposalStatusesByAssistantTurn: proposalStatusesByAssistantTurn
        )
    }

    // MARK: - Quote Crop PNG Persistence

    public func saveQuoteCropPNG(_ pngData: Data, project: String, quoteID: String) throws -> String {
        try ensureDir(cropsDirURL(project: project))
        let fileName = "\(Self.safePathComponent(quoteID)).png"
        let relPath = "crops/\(fileName)"
        let url = cropImageURL(project: project, relativePath: relPath)
        try writeData(pngData, to: url)
        return relPath
    }

    public func loadQuoteCropPNG(project: String, relativePath: String) -> Data? {
        let url = cropImageURL(project: project, relativePath: relativePath)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try? readData(at: url)
    }

    // MARK: - Long-Term Memory & Dreaming Persistence

    public func loadMemorySnapshot(project: String) -> AIMemorySnapshot {
        let global = loadMarkdownFile(at: globalMemoryFileURL())
        let projectMem = loadMarkdownFile(at: projectMemoryFileURL(project: project))
        let summaries = loadSceneSummaries(project: project)
        let dreamState = loadDreamState()
        return AIMemorySnapshot(
            globalMemory: global,
            projectMemory: projectMem,
            sceneSummaries: summaries,
            dreamState: dreamState
        )
    }

    public func saveGlobalMemory(_ markdown: String) throws {
        try ensureDir(globalMemoryDirURL())
        try writeData(Data(markdown.utf8), to: globalMemoryFileURL())
    }

    public func saveProjectMemory(_ markdown: String, project: String) throws {
        try ensureDir(projectAIDirURL(project: project))
        try writeData(Data(markdown.utf8), to: projectMemoryFileURL(project: project))
    }

    public func loadSceneSummaries(project: String) -> [String: CachedSceneSummary] {
        let url = sceneSummariesFileURL(project: project)
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? readData(at: url),
              let decoded = try? decoder.decode([String: CachedSceneSummary].self, from: data) else {
            return [:]
        }
        return decoded
    }

    public func saveSceneSummaries(_ summaries: [String: CachedSceneSummary], project: String) throws {
        try ensureDir(projectAIDirURL(project: project))
        try writeJSON(summaries, to: sceneSummariesFileURL(project: project))
    }

    public func loadDreamState() -> DreamState {
        let url = dreamStateFileURL()
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? readData(at: url),
              let decoded = try? decoder.decode(DreamState.self, from: data) else {
            return DreamState()
        }
        return decoded
    }

    public func saveDreamState(_ state: DreamState) throws {
        var capped = state
        if capped.log.count > 25 {
            capped.log = Array(capped.log.prefix(25))
        }
        try ensureDir(globalMemoryDirURL())
        try writeJSON(capped, to: dreamStateFileURL())
    }

    // MARK: - Private Atomic Coordinated I/O

    private func ensureDir(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    private func loadMarkdownFile(at url: URL) -> String {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? readData(at: url) else {
            return ""
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func readData(at url: URL) throws -> Data {
        try fileIO.coordinatedRead(at: url) { readURL in
            try Data(contentsOf: readURL)
        }
    }

    private func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let data = try encoder.encode(value)
        try writeData(data, to: url)
    }

    private func writeData(_ data: Data, to url: URL) throws {
        try ensureDir(url.deletingLastPathComponent())
        try fileIO.coordinatedWrite(at: url, options: .forReplacing) { writeURL in
            let tmpURL = writeURL
                .deletingLastPathComponent()
                .appendingPathComponent(".\(writeURL.lastPathComponent).tmp.\(UUID().uuidString)")
            try data.write(to: tmpURL, options: .atomic)
            _ = try FileManager.default.replaceItemAt(writeURL, withItemAt: tmpURL)
        }
    }

    private static func sortSummaries(_ summaries: [AIConversationSummary]) -> [AIConversationSummary] {
        summaries.sorted { lhs, rhs in
            if lhs.pinned != rhs.pinned { return lhs.pinned && !rhs.pinned }
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.createdAt > rhs.createdAt
        }
    }

    private static func safePathComponent(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let str = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return str.isEmpty ? "default" : str
    }
}
