import Foundation
import ExcalidrawCore

// MARK: - NSFileCoordinator Helper

/// Safe `NSFileCoordinator` wrapper enabling seamless interop with Apple Files app
/// and iCloud Drive ubiquity containers without deadlock or lost errors.
public struct CoordinatedFileIO: Sendable {
    public init() {}

    /// Executes a coordinated read against `url`.
    public func coordinatedRead<T>(
        at url: URL,
        options: NSFileCoordinator.ReadingOptions = [],
        accessor: (URL) throws -> T
    ) throws -> T {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinatorError: NSError?
        var innerResult: Result<T, Error>?

        coordinator.coordinate(readingItemAt: url, options: options, error: &coordinatorError) { readURL in
            innerResult = Result { try accessor(readURL) }
        }

        if let coordinatorError {
            throw WorkspaceError.ioError(coordinatorError.localizedDescription)
        }
        guard let innerResult else {
            throw WorkspaceError.ioError("Coordinated read did not execute for \(url.path)")
        }
        return try innerResult.get()
    }

    /// Executes a coordinated write against `url`.
    public func coordinatedWrite<T>(
        at url: URL,
        options: NSFileCoordinator.WritingOptions = [],
        accessor: (URL) throws -> T
    ) throws -> T {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinatorError: NSError?
        var innerResult: Result<T, Error>?

        coordinator.coordinate(writingItemAt: url, options: options, error: &coordinatorError) { writeURL in
            innerResult = Result { try accessor(writeURL) }
        }

        if let coordinatorError {
            throw WorkspaceError.ioError(coordinatorError.localizedDescription)
        }
        guard let innerResult else {
            throw WorkspaceError.ioError("Coordinated write did not execute for \(url.path)")
        }
        return try innerResult.get()
    }
}

// MARK: - Atomic Counter

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 1

    func next() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        let current = value
        value &+= 1
        return current
    }
}

private let tmpFileCounter = AtomicCounter()
private let localEventCounter = AtomicCounter()

// MARK: - LocalFileWorkspaceStore

/// Actor-based atomic local & iCloud Drive workspace store matching
/// `rust-server/src/storage.rs`'s directory layout and JSON schema byte-for-byte:
///
/// ```
/// <rootURL>/
///   projects/
///     <project-slug>/
///       project.json
///       scenes/
///         <scene-slug>.excalidraw
///         <scene-slug>.mmd
///         <scene-slug>.puml
///       assets/
///         <asset-id>.json
/// ```
public actor LocalFileWorkspaceStore: StudioWorkspaceClient {
    public nonisolated let rootURL: URL
    private let fileIO: CoordinatedFileIO
    private let autoBootstrap: Bool
    private var didBootstrap: Bool = false
    private nonisolated let broadcaster = EventBroadcaster<StudioLiveEvent>()

    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(
        rootURL: URL,
        autoBootstrap: Bool = true,
        fileIO: CoordinatedFileIO = CoordinatedFileIO()
    ) {
        self.rootURL = rootURL.standardizedFileURL
        self.autoBootstrap = autoBootstrap
        self.fileIO = fileIO

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        self.encoder = enc
        self.decoder = JSONDecoder()
    }

    /// Resolves the best default workspace directory on iOS/macOS, preferring an iCloud Drive
    /// ubiquity container (`Documents/ExcalidrawStudio`) when available, falling back to
    /// the app's local `Documents/ExcalidrawStudio` directory (visible in the Apple Files app
    /// when `UIFileSharingEnabled` and `LSSupportsOpeningDocumentsInPlace` are set).
    public static func defaultWorkspaceURL(
        iCloudContainerIdentifier: String? = nil,
        folderName: String = "ExcalidrawStudio"
    ) -> URL {
        let fm = FileManager.default
        if let containerURL = fm.url(forUbiquityContainerIdentifier: iCloudContainerIdentifier) {
            return containerURL
                .appendingPathComponent("Documents", isDirectory: true)
                .appendingPathComponent(folderName, isDirectory: true)
        }
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        return docs.appendingPathComponent(folderName, isDirectory: true)
    }

    // MARK: - Path Helpers (matching rust-server/src/storage.rs)

    public nonisolated func projectsDirURL() -> URL {
        rootURL.appendingPathComponent("projects", isDirectory: true)
    }

    public nonisolated func projectDirURL(_ project: String) -> URL {
        projectsDirURL().appendingPathComponent(project, isDirectory: true)
    }

    public nonisolated func projectMetaURL(_ project: String) -> URL {
        projectDirURL(project).appendingPathComponent("project.json", isDirectory: false)
    }

    public nonisolated func scenesDirURL(_ project: String) -> URL {
        projectDirURL(project).appendingPathComponent("scenes", isDirectory: true)
    }

    public nonisolated func sceneFileURL(project: String, scene: String) -> URL {
        scenesDirURL(project).appendingPathComponent("\(scene).excalidraw", isDirectory: false)
    }

    public nonisolated func mermaidFileURL(project: String, scene: String) -> URL {
        scenesDirURL(project).appendingPathComponent("\(scene).mmd", isDirectory: false)
    }

    public nonisolated func plantUMLFileURL(project: String, scene: String) -> URL {
        scenesDirURL(project).appendingPathComponent("\(scene).puml", isDirectory: false)
    }

    public nonisolated func assetsDirURL(_ project: String) -> URL {
        projectDirURL(project).appendingPathComponent("assets", isDirectory: true)
    }

    public nonisolated func assetFileURL(project: String, assetId: String) -> URL {
        assetsDirURL(project).appendingPathComponent("\(assetId).json", isDirectory: false)
    }

    // MARK: - Bootstrap

    /// Seeds the default workspace (`default` project with `architecture` and `scratchpad` scenes)
    /// when `projects/` contains no projects yet.
    public func bootstrapIfEmpty() async throws {
        try ensureDirectoryExists(projectsDirURL())
        didBootstrap = true
        let existing = try scanProjectsUnlocked()
        guard existing.isEmpty else { return }

        let now = Self.nowEpochSecs()
        let slug = "default"
        try ensureProjectDirs(slug)

        let archDoc = Self.bootstrapArchitectureDocument(nowSecs: now)
        let scratchDoc = ExcalidrawDocument(
            type: "excalidraw",
            version: 2,
            source: "excalidraw-studio-ios",
            elements: [],
            appState: ExcalidrawAppState(viewBackgroundColor: "#ffffff"),
            files: [:]
        )

        try atomicWriteJSON(archDoc, to: sceneFileURL(project: slug, scene: "architecture"))
        try atomicWriteJSON(scratchDoc, to: sceneFileURL(project: slug, scene: "scratchpad"))

        let project = ProjectSummary(
            slug: slug,
            name: "Default Workspace",
            createdAt: now,
            updatedAt: now,
            scenes: [
                SceneMeta(slug: "architecture", name: "System Architecture", updatedAt: now),
                SceneMeta(slug: "scratchpad", name: "Scratchpad", updatedAt: now)
            ]
        )
        try atomicWriteJSON(project, to: projectMetaURL(slug))
    }

    // MARK: - StudioWorkspaceClient

    public func listProjects() async throws -> [ProjectSummary] {
        if autoBootstrap && !didBootstrap {
            try await bootstrapIfEmpty()
        }
        return try scanProjectsUnlocked()
    }

    public func createProject(name rawName: String) async throws -> ProjectSummary {
        let name = try Self.normalizeDisplayName(rawName, fallback: "Untitled Project")
        try ensureDirectoryExists(projectsDirURL())

        let base = Self.slugify(name)
        let slug = uniqueProjectSlug(base: base)
        try ensureProjectDirs(slug)

        let now = Self.nowEpochSecs()
        let project = ProjectSummary(
            slug: slug,
            name: name,
            createdAt: now,
            updatedAt: now,
            scenes: []
        )
        try atomicWriteJSON(project, to: projectMetaURL(slug))
        emitLocalEvent(kind: "projects_changed", project: slug, scene: nil, updatedAt: now)
        return project
    }

    public func renameProject(slug: String, name rawName: String) async throws -> ProjectSummary {
        try Self.validateSlug(slug, label: "project")
        let name = try Self.normalizeDisplayName(rawName, fallback: "Untitled Project")

        var project = try readProjectUnlocked(slug)
        let now = Self.nowEpochSecs()
        project.name = name
        project.updatedAt = now
        try atomicWriteJSON(project, to: projectMetaURL(slug))
        emitLocalEvent(kind: "projects_changed", project: slug, scene: nil, updatedAt: now)
        return project
    }

    public func deleteProject(slug: String) async throws {
        try Self.validateSlug(slug, label: "project")
        let dir = projectDirURL(slug)
        guard FileManager.default.fileExists(atPath: dir.path) else {
            throw WorkspaceError.notFound("Project '\(slug)' not found")
        }
        try fileIO.coordinatedWrite(at: dir, options: .forDeleting) { target in
            try FileManager.default.removeItem(at: target)
        }
        emitLocalEvent(kind: "projects_changed", project: slug, scene: nil, updatedAt: Self.nowEpochSecs())
    }

    public func createScene(
        project projectSlug: String,
        name rawName: String,
        document: ExcalidrawDocument?,
        mermaid: String?,
        plantuml: String?
    ) async throws -> SceneMeta {
        try Self.validateSlug(projectSlug, label: "project")
        let name = try Self.normalizeDisplayName(rawName, fallback: "Untitled Diagram")

        var project = try readProjectUnlocked(projectSlug)
        try ensureProjectDirs(projectSlug)

        let existingSlugs = Set(project.scenes.map(\.slug))
        let sceneSlug = Self.uniqueSlug(base: Self.slugify(name), existing: existingSlugs)

        let doc = document ?? ExcalidrawDocument(
            type: "excalidraw",
            version: 2,
            source: "excalidraw-studio-ios",
            elements: [],
            appState: ExcalidrawAppState(viewBackgroundColor: "#ffffff"),
            files: [:]
        )

        // Persist embedded binary assets to assets/<id>.json (skip immutable assets already on disk).
        for (assetId, fileData) in doc.files {
            guard (try? Self.validateAssetId(assetId)) != nil else { continue }
            let assetURL = assetFileURL(project: projectSlug, assetId: assetId)
            if !FileManager.default.fileExists(atPath: assetURL.path) {
                try atomicWriteJSON(fileData, to: assetURL)
            }
        }

        let sceneURL = sceneFileURL(project: projectSlug, scene: sceneSlug)
        try atomicWriteJSON(doc, to: sceneURL)

        var wroteCode = false
        if let mermaid {
            try atomicWriteData(Data(mermaid.utf8), to: mermaidFileURL(project: projectSlug, scene: sceneSlug))
            wroteCode = true
        }
        if let plantuml {
            try atomicWriteData(Data(plantuml.utf8), to: plantUMLFileURL(project: projectSlug, scene: sceneSlug))
            wroteCode = true
        }
        if wroteCode && doc.elements.isEmpty {
            backdateSceneForCodeSync(sceneURL)
        }

        let now = Self.nowEpochSecs()
        let meta = SceneMeta(slug: sceneSlug, name: name, updatedAt: now)
        project.scenes.append(meta)
        project.updatedAt = now
        try atomicWriteJSON(project, to: projectMetaURL(projectSlug))

        emitLocalEvent(kind: "scene_created", project: projectSlug, scene: sceneSlug, updatedAt: now)
        return meta
    }

    public func getScene(project projectSlug: String, scene sceneSlug: String) async throws -> ExcalidrawDocument {
        try Self.validateSlug(projectSlug, label: "project")
        try Self.validateSlug(sceneSlug, label: "scene")

        let project = try readProjectUnlocked(projectSlug)
        guard project.scenes.contains(where: { $0.slug == sceneSlug }) else {
            throw WorkspaceError.notFound("Scene '\(sceneSlug)' not found in '\(projectSlug)'")
        }

        let url = sceneFileURL(project: projectSlug, scene: sceneSlug)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw WorkspaceError.notFound("Scene file missing for '\(projectSlug)/\(sceneSlug)'")
        }

        let data = try coordinatedReadData(at: url)
        var doc: ExcalidrawDocument
        do {
            doc = try decoder.decode(ExcalidrawDocument.self, from: data)
        } catch {
            throw WorkspaceError.decodingError(error.localizedDescription)
        }

        // Hydrate any missing assets referenced by active elements from assets/<id>.json
        let referencedIds = Self.extractAssetIds(from: doc)
        for assetId in referencedIds where doc.files[assetId] == nil {
            guard (try? Self.validateAssetId(assetId)) != nil else { continue }
            let assetURL = assetFileURL(project: projectSlug, assetId: assetId)
            guard FileManager.default.fileExists(atPath: assetURL.path) else { continue }
            if let assetBytes = try? coordinatedReadData(at: assetURL),
               let binaryFile = try? decoder.decode(ExcalidrawBinaryFile.self, from: assetBytes) {
                doc.files[assetId] = binaryFile
            }
        }

        return doc
    }

    public func saveScene(
        project projectSlug: String,
        scene sceneSlug: String,
        document: ExcalidrawDocument,
        mermaid: String?,
        plantuml: String?
    ) async throws -> SaveSceneResult {
        try Self.validateSlug(projectSlug, label: "project")
        try Self.validateSlug(sceneSlug, label: "scene")

        var project = try readProjectUnlocked(projectSlug)
        guard let sceneIdx = project.scenes.firstIndex(where: { $0.slug == sceneSlug }) else {
            throw WorkspaceError.notFound("Scene '\(sceneSlug)' not found in '\(projectSlug)'")
        }

        try ensureProjectDirs(projectSlug)
        let sceneURL = sceneFileURL(project: projectSlug, scene: sceneSlug)

        // Persist any new binary files passed in `document.files` to `assets/<id>.json`,
        // skipping content-addressed assets that already exist on disk.
        for (assetId, binaryFile) in document.files {
            guard (try? Self.validateAssetId(assetId)) != nil else { continue }
            let assetURL = assetFileURL(project: projectSlug, assetId: assetId)
            if !FileManager.default.fileExists(atPath: assetURL.path) {
                try atomicWriteJSON(binaryFile, to: assetURL)
            }
        }

        // Collect all referenced asset IDs from active elements and explicit `document.files`.
        var requestedIds = Set(document.files.keys)
        for id in Self.extractAssetIds(from: document) {
            requestedIds.insert(id)
        }

        var hydratedFiles: [String: ExcalidrawBinaryFile] = [:]
        hydratedFiles.reserveCapacity(requestedIds.count)
        var lazyPreviousFiles: [String: ExcalidrawBinaryFile]?

        for id in requestedIds {
            guard (try? Self.validateAssetId(id)) != nil else { continue }
            // Fast path 1: reuse in-memory binary file directly (zero disk read or JSON decode).
            if let inline = document.files[id] {
                hydratedFiles[id] = inline
                continue
            }
            // Fast path 2: hydrate from `assets/<id>.json` when omitted from `document.files`.
            let assetURL = assetFileURL(project: projectSlug, assetId: id)
            if FileManager.default.fileExists(atPath: assetURL.path),
               let raw = try? coordinatedReadData(at: assetURL),
               let parsed = try? decoder.decode(ExcalidrawBinaryFile.self, from: raw) {
                hydratedFiles[id] = parsed
                continue
            }
            // Rare fallback: lazily decode previous `.excalidraw` file at most once if asset only existed inline on disk.
            if lazyPreviousFiles == nil {
                if FileManager.default.fileExists(atPath: sceneURL.path),
                   let prevBytes = try? coordinatedReadData(at: sceneURL),
                   let prevDoc = try? decoder.decode(ExcalidrawDocument.self, from: prevBytes) {
                    lazyPreviousFiles = prevDoc.files
                } else {
                    lazyPreviousFiles = [:]
                }
            }
            if let fallback = lazyPreviousFiles?[id] {
                hydratedFiles[id] = fallback
            }
        }

        var normalizedDoc = document
        normalizedDoc.type = "excalidraw"
        normalizedDoc.version = 2
        if normalizedDoc.source.isEmpty {
            normalizedDoc.source = "excalidraw-studio-ios"
        }
        normalizedDoc.files = hydratedFiles

        try atomicWriteJSON(normalizedDoc, to: sceneURL)

        if let mermaid {
            try atomicWriteData(Data(mermaid.utf8), to: mermaidFileURL(project: projectSlug, scene: sceneSlug))
        }
        if let plantuml {
            try atomicWriteData(Data(plantuml.utf8), to: plantUMLFileURL(project: projectSlug, scene: sceneSlug))
        }

        let now = Self.nowEpochSecs()
        project.scenes[sceneIdx].updatedAt = now
        project.updatedAt = now
        try atomicWriteJSON(project, to: projectMetaURL(projectSlug))

        emitLocalEvent(kind: "scene_updated", project: projectSlug, scene: sceneSlug, updatedAt: now)
        return SaveSceneResult(ok: true, updatedAt: now, savedPath: sceneURL.path)
    }

    public func saveAsset(
        project projectSlug: String,
        assetId: String,
        file: ExcalidrawBinaryFile
    ) async throws {
        try Self.validateSlug(projectSlug, label: "project")
        try Self.validateAssetId(assetId)
        _ = try readProjectUnlocked(projectSlug)
        try ensureProjectDirs(projectSlug)
        try atomicWriteJSON(file, to: assetFileURL(project: projectSlug, assetId: assetId))
    }

    public func getSceneCode(project projectSlug: String, scene sceneSlug: String) async throws -> SceneCodeDocument {
        try Self.validateSlug(projectSlug, label: "project")
        try Self.validateSlug(sceneSlug, label: "scene")

        let project = try readProjectUnlocked(projectSlug)
        guard project.scenes.contains(where: { $0.slug == sceneSlug }) else {
            throw WorkspaceError.notFound("Scene '\(sceneSlug)' not found in '\(projectSlug)'")
        }

        let sceneURL = sceneFileURL(project: projectSlug, scene: sceneSlug)
        let mmdURL = mermaidFileURL(project: projectSlug, scene: sceneSlug)
        let pumlURL = plantUMLFileURL(project: projectSlug, scene: sceneSlug)

        let fm = FileManager.default
        let mermaid: String?
        if fm.fileExists(atPath: mmdURL.path) {
            let bytes = try coordinatedReadData(at: mmdURL)
            mermaid = String(decoding: bytes, as: UTF8.self)
        } else {
            mermaid = nil
        }

        let plantuml: String?
        if fm.fileExists(atPath: pumlURL.path) {
            let bytes = try coordinatedReadData(at: pumlURL)
            plantuml = String(decoding: bytes, as: UTF8.self)
        } else {
            plantuml = nil
        }

        // Exact 1200ms mtime threshold matching rust-server/src/storage.rs
        var externalChange: String? = nil
        if let sceneMtime = modificationDate(of: sceneURL) {
            let threshold = sceneMtime.addingTimeInterval(1.2)
            let mmdMtime = modificationDate(of: mmdURL)
            let pumlMtime = modificationDate(of: pumlURL)

            let mmdNewer = mmdMtime.flatMap { $0 > threshold ? $0 : nil }
            let pumlNewer = pumlMtime.flatMap { $0 > threshold ? $0 : nil }

            switch (mmdNewer, pumlNewer) {
            case let (mt?, pt?):
                externalChange = mt >= pt ? "mermaid" : "plantuml"
            case (.some, .none):
                externalChange = "mermaid"
            case (.none, .some):
                externalChange = "plantuml"
            case (.none, .none):
                externalChange = nil
            }
        }

        return SceneCodeDocument(
            mermaid: mermaid,
            plantuml: plantuml,
            mmdPath: mmdURL.path,
            pumlPath: pumlURL.path,
            externalChange: externalChange
        )
    }

    public func saveSceneCode(
        project projectSlug: String,
        scene sceneSlug: String,
        mermaid: String?,
        plantuml: String?
    ) async throws -> SaveSceneCodeResult {
        try Self.validateSlug(projectSlug, label: "project")
        try Self.validateSlug(sceneSlug, label: "scene")

        let project = try readProjectUnlocked(projectSlug)
        guard project.scenes.contains(where: { $0.slug == sceneSlug }) else {
            throw WorkspaceError.notFound("Scene '\(sceneSlug)' not found in '\(projectSlug)'")
        }
        try ensureProjectDirs(projectSlug)

        let mmdURL = mermaidFileURL(project: projectSlug, scene: sceneSlug)
        let pumlURL = plantUMLFileURL(project: projectSlug, scene: sceneSlug)
        var wroteCode = false
        if let mermaid {
            try atomicWriteData(Data(mermaid.utf8), to: mmdURL)
            wroteCode = true
        }
        if let plantuml {
            try atomicWriteData(Data(plantuml.utf8), to: pumlURL)
            wroteCode = true
        }
        if wroteCode {
            backdateSceneForCodeSync(sceneFileURL(project: projectSlug, scene: sceneSlug))
        }

        emitLocalEvent(
            kind: "scene_code_updated",
            project: projectSlug,
            scene: sceneSlug,
            updatedAt: Self.nowEpochSecs()
        )
        return SaveSceneCodeResult(ok: true, mmdPath: mmdURL.path, pumlPath: pumlURL.path)
    }

    public func renameOrMoveScene(
        project projectSlug: String,
        scene sceneSlug: String,
        name: String?,
        targetProject: String?
    ) async throws -> UpdatedSceneLocation {
        try Self.validateSlug(projectSlug, label: "project")
        try Self.validateSlug(sceneSlug, label: "scene")

        var srcProject = try readProjectUnlocked(projectSlug)
        guard let idx = srcProject.scenes.firstIndex(where: { $0.slug == sceneSlug }) else {
            throw WorkspaceError.notFound("Scene '\(sceneSlug)' not found in '\(projectSlug)'")
        }

        let now = Self.nowEpochSecs()
        var meta = srcProject.scenes[idx]
        if let rawName = name {
            meta.name = try Self.normalizeDisplayName(rawName, fallback: meta.name)
        }

        if let targetSlug = targetProject, targetSlug != projectSlug {
            try Self.validateSlug(targetSlug, label: "target_project")
            var dstProject = try readProjectUnlocked(targetSlug)
            try ensureProjectDirs(targetSlug)

            let existing = Set(dstProject.scenes.map(\.slug))
            let newSceneSlug = Self.uniqueSlug(base: meta.slug, existing: existing)

            let srcSceneURL = sceneFileURL(project: projectSlug, scene: sceneSlug)
            let dstSceneURL = sceneFileURL(project: targetSlug, scene: newSceneSlug)
            let fm = FileManager.default

            if fm.fileExists(atPath: srcSceneURL.path) {
                let bytes = try coordinatedReadData(at: srcSceneURL)
                if let doc = try? decoder.decode(ExcalidrawDocument.self, from: bytes) {
                    var assetIds = Set(Self.extractAssetIds(from: doc))
                    for key in doc.files.keys {
                        assetIds.insert(key)
                    }
                    for assetId in assetIds {
                        guard (try? Self.validateAssetId(assetId)) != nil else { continue }
                        let srcAssetURL = assetFileURL(project: projectSlug, assetId: assetId)
                        let dstAssetURL = assetFileURL(project: targetSlug, assetId: assetId)
                        if fm.fileExists(atPath: srcAssetURL.path) && !fm.fileExists(atPath: dstAssetURL.path) {
                            let assetBytes = try coordinatedReadData(at: srcAssetURL)
                            try atomicWriteData(assetBytes, to: dstAssetURL)
                        }
                    }
                }
                try atomicWriteData(bytes, to: dstSceneURL)
                try? removeFileCoordinated(at: srcSceneURL)
            }

            // Move companion .mmd and .puml files if present
            let codePairs: [(URL, URL)] = [
                (mermaidFileURL(project: projectSlug, scene: sceneSlug), mermaidFileURL(project: targetSlug, scene: newSceneSlug)),
                (plantUMLFileURL(project: projectSlug, scene: sceneSlug), plantUMLFileURL(project: targetSlug, scene: newSceneSlug))
            ]
            for (srcCode, dstCode) in codePairs where fm.fileExists(atPath: srcCode.path) {
                let codeBytes = try coordinatedReadData(at: srcCode)
                try atomicWriteData(codeBytes, to: dstCode)
                try? removeFileCoordinated(at: srcCode)
            }

            srcProject.scenes.remove(at: idx)
            srcProject.updatedAt = now
            try atomicWriteJSON(srcProject, to: projectMetaURL(projectSlug))

            meta.slug = newSceneSlug
            meta.updatedAt = now
            dstProject.scenes.append(meta)
            dstProject.updatedAt = now
            try atomicWriteJSON(dstProject, to: projectMetaURL(targetSlug))

            emitLocalEvent(kind: "projects_changed", project: targetSlug, scene: meta.slug, updatedAt: now)
            return UpdatedSceneLocation(project: targetSlug, scene: meta)
        }

        meta.updatedAt = now
        srcProject.scenes[idx] = meta
        srcProject.updatedAt = now
        try atomicWriteJSON(srcProject, to: projectMetaURL(projectSlug))

        emitLocalEvent(kind: "projects_changed", project: projectSlug, scene: meta.slug, updatedAt: now)
        return UpdatedSceneLocation(project: projectSlug, scene: meta)
    }

    public func deleteScene(project projectSlug: String, scene sceneSlug: String) async throws {
        try Self.validateSlug(projectSlug, label: "project")
        try Self.validateSlug(sceneSlug, label: "scene")

        var project = try readProjectUnlocked(projectSlug)
        guard let idx = project.scenes.firstIndex(where: { $0.slug == sceneSlug }) else {
            throw WorkspaceError.notFound("Scene '\(sceneSlug)' not found in '\(projectSlug)'")
        }

        let now = Self.nowEpochSecs()
        project.scenes.remove(at: idx)
        project.updatedAt = now
        try atomicWriteJSON(project, to: projectMetaURL(projectSlug))

        let fm = FileManager.default
        let sceneURL = sceneFileURL(project: projectSlug, scene: sceneSlug)
        if fm.fileExists(atPath: sceneURL.path) {
            try removeFileCoordinated(at: sceneURL)
        }
        for codeURL in [
            mermaidFileURL(project: projectSlug, scene: sceneSlug),
            plantUMLFileURL(project: projectSlug, scene: sceneSlug)
        ] where fm.fileExists(atPath: codeURL.path) {
            try? removeFileCoordinated(at: codeURL)
        }

        emitLocalEvent(kind: "projects_changed", project: projectSlug, scene: sceneSlug, updatedAt: now)
    }

    public func storageStatus() async throws -> StorageConfigStatus {
        StorageConfigStatus(
            dataDir: rootURL.path,
            defaultDataDir: rootURL.path,
            isCustomDataDir: false
        )
    }

    public nonisolated func liveEvents() -> AsyncStream<StudioLiveEvent> {
        broadcaster.subscribe()
    }

    // MARK: - Validation & Slug Utilities (matching rust-server/src/storage.rs)

    public static func validateSlug(_ value: String, label: String) throws {
        let utf8 = value.utf8
        guard !utf8.isEmpty && utf8.count <= 120 else {
            throw WorkspaceError.invalidSlug(label: label, value: value)
        }
        let valid = utf8.allSatisfy { b in
            (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x2D || b == 0x5F
        }
        guard valid else {
            throw WorkspaceError.invalidSlug(label: label, value: value)
        }
    }

    public static func validateAssetId(_ value: String) throws {
        let utf8 = value.utf8
        guard !utf8.isEmpty && utf8.count <= 160 else {
            throw WorkspaceError.invalidAssetId(value)
        }
        let valid = utf8.allSatisfy { b in
            (b >= 0x61 && b <= 0x7A)
                || (b >= 0x41 && b <= 0x5A)
                || (b >= 0x30 && b <= 0x39)
                || b == 0x2D
                || b == 0x5F
        }
        guard valid else {
            throw WorkspaceError.invalidAssetId(value)
        }
    }

    public static func slugify(_ raw: String) -> String {
        var out = ""
        var prevDash = false
        for scalar in raw.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars {
            let v = scalar.value
            if (v >= 0x61 && v <= 0x7A) || (v >= 0x30 && v <= 0x39) {
                out.unicodeScalars.append(scalar)
                prevDash = false
            } else if v >= 0x41 && v <= 0x5A {
                out.unicodeScalars.append(UnicodeScalar(v + 32)!)
                prevDash = false
            } else if !prevDash && !out.isEmpty {
                out.append("-")
                prevDash = true
            }
        }
        while out.hasSuffix("-") {
            out.removeLast()
        }
        if out.count > 64 {
            out = String(out.prefix(64))
            while out.hasSuffix("-") {
                out.removeLast()
            }
        }
        return out.isEmpty ? "untitled" : out
    }

    public static func normalizeDisplayName(_ raw: String, fallback: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return fallback
        }
        guard trimmed.utf8.count <= 160 else {
            throw WorkspaceError.badRequest("Name must be 160 characters or fewer")
        }
        return trimmed
    }

    public static func uniqueSlug(base: String, existing: Set<String>) -> String {
        if !existing.contains(base) {
            return base
        }
        for i in 2..<10_000 {
            let candidate = "\(base)-\(i)"
            if !existing.contains(candidate) {
                return candidate
            }
        }
        return "\(base)-\(nowEpochSecs())"
    }

    // MARK: - Internal Disk Operations

    private static func nowEpochSecs() -> UInt64 {
        UInt64(max(0, Date().timeIntervalSince1970))
    }

    private func emitLocalEvent(kind: String, project: String?, scene: String?, updatedAt: UInt64) {
        let seq = localEventCounter.next()
        let event = StudioLiveEvent(
            eventId: "local-\(updatedAt)-\(seq)",
            kind: kind,
            project: project,
            scene: scene,
            source: "local",
            clientId: nil,
            updatedAt: updatedAt
        )
        broadcaster.broadcast(event)
    }

    private func ensureDirectoryExists(_ url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw WorkspaceError.ioError("Failed to create directory \(url.path): \(error.localizedDescription)")
        }
    }

    private func ensureProjectDirs(_ project: String) throws {
        try ensureDirectoryExists(scenesDirURL(project))
        try ensureDirectoryExists(assetsDirURL(project))
    }

    private func uniqueProjectSlug(base: String) -> String {
        let fm = FileManager.default
        if !fm.fileExists(atPath: projectDirURL(base).path) {
            return base
        }
        for i in 2..<10_000 {
            let candidate = "\(base)-\(i)"
            if !fm.fileExists(atPath: projectDirURL(candidate).path) {
                return candidate
            }
        }
        return "\(base)-\(Self.nowEpochSecs())"
    }

    private func scanProjectsUnlocked() throws -> [ProjectSummary] {
        let root = projectsDirURL()
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else {
            return []
        }

        let entries: [URL]
        do {
            entries = try fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            throw WorkspaceError.ioError(error.localizedDescription)
        }

        var projects: [ProjectSummary] = []
        for entry in entries {
            let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }
            let metaURL = entry.appendingPathComponent("project.json", isDirectory: false)
            guard fm.fileExists(atPath: metaURL.path) else { continue }
            if let data = try? coordinatedReadData(at: metaURL),
               let proj = try? decoder.decode(ProjectSummary.self, from: data) {
                projects.append(proj)
            }
        }

        projects.sort { a, b in
            if a.createdAt != b.createdAt {
                return a.createdAt < b.createdAt
            }
            return a.slug < b.slug
        }
        return projects
    }

    private func readProjectUnlocked(_ project: String) throws -> ProjectSummary {
        let metaURL = projectMetaURL(project)
        guard FileManager.default.fileExists(atPath: metaURL.path) else {
            throw WorkspaceError.notFound("Project '\(project)' not found")
        }
        let data = try coordinatedReadData(at: metaURL)
        do {
            return try decoder.decode(ProjectSummary.self, from: data)
        } catch {
            throw WorkspaceError.decodingError("Invalid project.json for '\(project)': \(error.localizedDescription)")
        }
    }

    private func coordinatedReadData(at url: URL) throws -> Data {
        try fileIO.coordinatedRead(at: url) { readURL in
            do {
                return try Data(contentsOf: readURL)
            } catch {
                throw WorkspaceError.ioError("Failed reading \(readURL.path): \(error.localizedDescription)")
            }
        }
    }

    private func atomicWriteJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let data: Data
        do {
            data = try encoder.encode(value)
        } catch {
            throw WorkspaceError.encodingError(error.localizedDescription)
        }
        try atomicWriteData(data, to: url)
    }

    private func atomicWriteData(_ data: Data, to url: URL) throws {
        try ensureDirectoryExists(url.deletingLastPathComponent())
        try fileIO.coordinatedWrite(at: url, options: .forReplacing) { targetURL in
            let parent = targetURL.deletingLastPathComponent()
            let seq = tmpFileCounter.next()
            let pid = ProcessInfo.processInfo.processIdentifier
            let tmpURL = parent.appendingPathComponent(".\(targetURL.lastPathComponent).tmp.\(pid).\(seq)")

            do {
                FileManager.default.createFile(atPath: tmpURL.path, contents: nil)
                let handle = try FileHandle(forWritingTo: tmpURL)
                do {
                    try handle.write(contentsOf: data)
                    try handle.synchronize()
                    try handle.close()
                } catch {
                    try? handle.close()
                    throw error
                }

                // Atomic POSIX rename matching rust-server/src/storage.rs
                if Darwin.rename(tmpURL.path, targetURL.path) != 0 {
                    let errCode = errno
                    try? FileManager.default.removeItem(at: tmpURL)
                    throw WorkspaceError.ioError(
                        "Atomic rename failed for \(targetURL.path): \(String(cString: strerror(errCode)))"
                    )
                }
            } catch let error as WorkspaceError {
                try? FileManager.default.removeItem(at: tmpURL)
                throw error
            } catch {
                try? FileManager.default.removeItem(at: tmpURL)
                throw WorkspaceError.ioError("Atomic write failed for \(targetURL.path): \(error.localizedDescription)")
            }
        }
    }

    private func removeFileCoordinated(at url: URL) throws {
        try fileIO.coordinatedWrite(at: url, options: .forDeleting) { target in
            do {
                try FileManager.default.removeItem(at: target)
            } catch {
                throw WorkspaceError.ioError(error.localizedDescription)
            }
        }
    }

    private func modificationDate(of url: URL) -> Date? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return nil
        }
        return attrs[.modificationDate] as? Date
    }

    /// Backdates `<scene>.excalidraw` by 2 seconds when companion `.mmd`/`.puml` code is
    /// written independently, matching `rust-server/src/storage.rs`'s `backdate_scene_for_code_sync`.
    private func backdateSceneForCodeSync(_ sceneURL: URL) {
        guard let mtime = modificationDate(of: sceneURL) else { return }
        let earlier = mtime.addingTimeInterval(-2.0)
        try? FileManager.default.setAttributes([.modificationDate: earlier], ofItemAtPath: sceneURL.path)
    }

    private static func extractAssetIds(from doc: ExcalidrawDocument) -> [String] {
        var ids = Set<String>()
        for el in doc.elements where !el.isDeleted {
            if let fileId = el.fileId, !fileId.isEmpty {
                ids.insert(fileId)
            }
        }
        return Array(ids)
    }

    // MARK: - Default Architecture Bootstrap Scene (matching rust-server/src/storage.rs)

    public static func bootstrapArchitectureDocument(nowSecs: UInt64 = UInt64(Date().timeIntervalSince1970)) -> ExcalidrawDocument {
        let updatedMs = Int64(nowSecs) * 1000

        func makeRect(
            id: String,
            index: String,
            x: Double,
            y: Double,
            w: Double,
            h: Double,
            stroke: String,
            bg: String,
            textId: String,
            seed: Int
        ) -> ExcalidrawElement {
            ExcalidrawElement(
                id: id,
                type: .rectangle,
                x: x,
                y: y,
                width: w,
                height: h,
                strokeColor: stroke,
                backgroundColor: bg,
                fillStyle: FillStyle.solid.rawValue,
                strokeWidth: 2,
                strokeStyle: StrokeStyle.solid.rawValue,
                roughness: 1,
                opacity: 100,
                groupIds: [],
                frameId: nil,
                index: index,
                roundness: .adaptive,
                seed: seed,
                version: 1,
                versionNonce: seed + 10,
                isDeleted: false,
                boundElements: [BoundElement(id: textId, type: "text")],
                updated: updatedMs
            )
        }

        func makeText(
            id: String,
            index: String,
            x: Double,
            y: Double,
            w: Double,
            h: Double,
            stroke: String,
            text: String,
            containerId: String?,
            seed: Int
        ) -> ExcalidrawElement {
            ExcalidrawElement(
                id: id,
                type: .text,
                x: x,
                y: y,
                width: w,
                height: h,
                strokeColor: stroke,
                backgroundColor: "transparent",
                fillStyle: FillStyle.solid.rawValue,
                strokeWidth: 2,
                strokeStyle: StrokeStyle.solid.rawValue,
                roughness: 1,
                opacity: 100,
                groupIds: [],
                frameId: nil,
                index: index,
                roundness: nil,
                seed: seed,
                version: 1,
                versionNonce: seed + 10,
                isDeleted: false,
                boundElements: nil,
                updated: updatedMs,
                text: text,
                fontSize: 16,
                fontFamily: 5,
                textAlign: TextAlign.center.rawValue,
                verticalAlign: VerticalAlign.middle.rawValue,
                containerId: containerId,
                originalText: text,
                autoResize: true,
                lineHeight: 1.25
            )
        }

        func makeArrow(
            id: String,
            index: String,
            x: Double,
            y: Double,
            dx: Double,
            dy: Double,
            stroke: String,
            seed: Int
        ) -> ExcalidrawElement {
            ExcalidrawElement(
                id: id,
                type: .arrow,
                x: x,
                y: y,
                width: max(abs(dx), 1.0),
                height: abs(dy),
                strokeColor: stroke,
                backgroundColor: "transparent",
                fillStyle: FillStyle.solid.rawValue,
                strokeWidth: 2,
                strokeStyle: StrokeStyle.solid.rawValue,
                roughness: 1,
                opacity: 100,
                groupIds: [],
                frameId: nil,
                index: index,
                roundness: .proportional,
                seed: seed,
                version: 1,
                versionNonce: seed + 10,
                isDeleted: false,
                boundElements: [],
                updated: updatedMs,
                points: [[0.0, 0.0], [dx, dy]],
                lastCommittedPoint: nil,
                startBinding: nil,
                endBinding: nil,
                startArrowhead: nil,
                endArrowhead: ArrowheadType.arrow.rawValue,
                elbowed: false
            )
        }

        let elements: [ExcalidrawElement] = [
            makeRect(id: "box-browser", index: "a0", x: 40, y: 100, w: 230, h: 130, stroke: "#1971c2", bg: "#e7f5ff", textId: "txt-browser", seed: 101),
            makeText(id: "txt-browser", index: "a1", x: 55, y: 125, w: 200, h: 80, stroke: "#1971c2", text: "1. Browser Excalidraw UI\nSidebar + onChange\nexportScene(PNG/SVG)", containerId: "box-browser", seed: 102),
            makeArrow(id: "arr-1", index: "a2", x: 275, y: 165, dx: 70, dy: 0, stroke: "#495057", seed: 103),
            makeRect(id: "box-rust", index: "a3", x: 350, y: 100, w: 230, h: 130, stroke: "#e67700", bg: "#fff4e6", textId: "txt-rust", seed: 104),
            makeText(id: "txt-rust", index: "a4", x: 365, y: 125, w: 200, h: 80, stroke: "#e67700", text: "2. Rust Axum Server\nStatic ServeDir + /api/*\nCoalescing Worker", containerId: "box-rust", seed: 105),
            makeArrow(id: "arr-2", index: "a5", x: 585, y: 140, dx: 70, dy: -35, stroke: "#2f9e44", seed: 106),
            makeRect(id: "box-disk", index: "a6", x: 660, y: 40, w: 230, h: 120, stroke: "#2f9e44", bg: "#ebfbee", textId: "txt-disk", seed: 107),
            makeText(id: "txt-disk", index: "a7", x: 675, y: 60, w: 200, h: 80, stroke: "#2f9e44", text: "3. Local Atomic Store\nprojects/<slug>/scenes/\n.excalidraw + assets", containerId: "box-disk", seed: 108),
            makeArrow(id: "arr-3", index: "a8", x: 585, y: 195, dx: 70, dy: 35, stroke: "#7950f2", seed: 109),
            makeRect(id: "box-codesync", index: "a9", x: 660, y: 195, w: 230, h: 120, stroke: "#7950f2", bg: "#f3f0ff", textId: "txt-codesync", seed: 110),
            makeText(id: "txt-codesync", index: "aA", x: 675, y: 215, w: 200, h: 80, stroke: "#7950f2", text: "4. Two-Way Code Sync\nMermaid (.mmd) & PlantUML\nLive Canvas <-> Code", containerId: "box-codesync", seed: 111)
        ]

        return ExcalidrawDocument(
            type: "excalidraw",
            version: 2,
            source: "excalidraw-studio-ios",
            elements: elements,
            appState: ExcalidrawAppState(viewBackgroundColor: "#ffffff"),
            files: [:]
        )
    }
}
