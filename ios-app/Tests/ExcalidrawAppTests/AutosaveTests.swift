import ExcalidrawApp
import ExcalidrawCore
import ExcalidrawSync
import Foundation
import Testing

/// Thread-safe spy `StudioWorkspaceClient` for verifying dirty-gated autosave behavior.
private actor SpyWorkspaceClient: StudioWorkspaceClient {
    var saveCount: Int = 0
    var savedElementCounts: [Int] = []
    var artificialSaveDelayNs: UInt64 = 0
    private var onSaveStarted: (@Sendable () -> Void)?

    func setSaveDelay(_ ns: UInt64, onSaveStarted: (@Sendable () -> Void)? = nil) {
        self.artificialSaveDelayNs = ns
        self.onSaveStarted = onSaveStarted
    }

    func listProjects() async throws -> [ProjectSummary] {
        [
            ProjectSummary(
                slug: "default",
                name: "Default",
                createdAt: 1,
                updatedAt: 1,
                scenes: [SceneMeta(slug: "board", name: "Board", updatedAt: 1)]
            )
        ]
    }

    func createProject(name: String) async throws -> ProjectSummary {
        ProjectSummary(slug: "new", name: name, createdAt: 1, updatedAt: 1, scenes: [])
    }

    func renameProject(slug: String, name: String) async throws -> ProjectSummary {
        ProjectSummary(slug: slug, name: name, createdAt: 1, updatedAt: 1, scenes: [])
    }

    func deleteProject(slug: String) async throws {}

    func createScene(
        project: String,
        name: String,
        document: ExcalidrawDocument?,
        mermaid: String?,
        plantuml: String?
    ) async throws -> SceneMeta {
        SceneMeta(slug: "new", name: name, updatedAt: 1)
    }

    func getScene(project: String, scene: String) async throws -> ExcalidrawDocument {
        .empty()
    }

    func saveScene(
        project: String,
        scene: String,
        document: ExcalidrawDocument,
        mermaid: String?,
        plantuml: String?
    ) async throws -> SaveSceneResult {
        onSaveStarted?()
        if artificialSaveDelayNs > 0 {
            try await Task.sleep(nanoseconds: artificialSaveDelayNs)
        }
        saveCount += 1
        savedElementCounts.append(document.activeElements.count)
        return SaveSceneResult(ok: true, updatedAt: UInt64(saveCount))
    }

    func saveAsset(project: String, assetId: String, file: ExcalidrawBinaryFile) async throws {}

    func getSceneCode(project: String, scene: String) async throws -> SceneCodeDocument {
        SceneCodeDocument(mermaid: nil, plantuml: nil, mmdPath: "", pumlPath: "", externalChange: nil)
    }

    func saveSceneCode(
        project: String,
        scene: String,
        mermaid: String?,
        plantuml: String?
    ) async throws -> SaveSceneCodeResult {
        SaveSceneCodeResult(ok: true, mmdPath: "", pumlPath: "")
    }

    func renameOrMoveScene(
        project: String,
        scene: String,
        name: String?,
        targetProject: String?
    ) async throws -> UpdatedSceneLocation {
        UpdatedSceneLocation(project: targetProject ?? project, scene: SceneMeta(slug: scene, name: name ?? scene, updatedAt: 1))
    }

    func deleteScene(project: String, scene: String) async throws {}

    func storageStatus() async throws -> StorageConfigStatus {
        StorageConfigStatus(dataDir: "/tmp/spy", defaultDataDir: "/tmp/spy", isCustomDataDir: false)
    }

    nonisolated func liveEvents() -> AsyncStream<StudioLiveEvent> {
        AsyncStream { _ in }
    }
}

@Suite("ExcalidrawApp Autosave")
struct AutosaveTests {

    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "dev.excalidraw.studio.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    @Test("Default interval is 5s and idle workspace runs zero timers and zero saves")
    @MainActor
    func idleWorkspacePerformsZeroSaves() async throws {
        let spy = SpyWorkspaceClient()
        let vm = WorkspaceViewModel(
            userDefaults: makeIsolatedDefaults(),
            initialClient: spy,
            autosaveDelayOverrideNanoseconds: 40_000_000 // 40ms simulated 5s window
        )

        #expect(vm.autosaveInterval == .fiveSeconds)

        await vm.bootstrapIfNeeded()
        #expect(!vm.hasUnsavedChanges)
        #expect(!vm.hasScheduledAutosaveTimer)

        // Stay idle well past multiple intervals -> zero timers, zero saves.
        try await Task.sleep(nanoseconds: 140_000_000)
        #expect(await spy.saveCount == 0)
        #expect(!vm.hasScheduledAutosaveTimer)

        // flushPendingAutosave when idle is also a complete no-op.
        await vm.flushPendingAutosave()
        #expect(await spy.saveCount == 0)
    }

    @Test("Dirty-gated interval batches rapid edits into one save then stops completely when idle")
    @MainActor
    func dirtyGatedBatchesEditsAndStopsWhenClean() async throws {
        let spy = SpyWorkspaceClient()
        let vm = WorkspaceViewModel(
            userDefaults: makeIsolatedDefaults(),
            initialClient: spy,
            autosaveDelayOverrideNanoseconds: 60_000_000 // 60ms simulated interval
        )
        await vm.bootstrapIfNeeded()

        // Make 3 rapid edits inside one interval -> only 1 timer runs, producing 1 batched save.
        vm.sceneStore.addElement(ExcalidrawElement.makeRectangle(id: "r1", x: 0, y: 0, width: 50, height: 50))
        #expect(vm.hasUnsavedChanges)
        #expect(vm.hasScheduledAutosaveTimer)

        try await Task.sleep(nanoseconds: 15_000_000)
        vm.sceneStore.addElement(ExcalidrawElement.makeRectangle(id: "r2", x: 60, y: 0, width: 50, height: 50))
        vm.sceneStore.addElement(ExcalidrawElement.makeRectangle(id: "r3", x: 120, y: 0, width: 50, height: 50))

        // Wait for the single scheduled timer to fire.
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(await spy.saveCount == 1)
        #expect(await spy.savedElementCounts == [3])
        #expect(!vm.hasUnsavedChanges)
        #expect(!vm.hasScheduledAutosaveTimer)

        // Remain idle for 2 more intervals -> still exactly 1 save (never saves while idle).
        try await Task.sleep(nanoseconds: 140_000_000)
        #expect(await spy.saveCount == 1)
        #expect(!vm.hasScheduledAutosaveTimer)
    }

    @Test("Edit made while save is in flight is preserved and triggers one trailing save")
    @MainActor
    func midSaveEditIsNeverDropped() async throws {
        let spy = SpyWorkspaceClient()
        let vm = WorkspaceViewModel(
            userDefaults: makeIsolatedDefaults(),
            initialClient: spy,
            autosaveDelayOverrideNanoseconds: 35_000_000
        )
        await vm.bootstrapIfNeeded()

        await spy.setSaveDelay(60_000_000) // slow save (60ms)
        vm.sceneStore.addElement(ExcalidrawElement.makeRectangle(id: "first", x: 0, y: 0, width: 40, height: 40))

        // Start save #1 manually while injecting edit #2 mid-flight.
        let saveTask = Task { @MainActor in
            await vm.performSaveNow(force: false)
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        vm.sceneStore.addElement(ExcalidrawElement.makeRectangle(id: "second", x: 80, y: 0, width: 40, height: 40))

        await saveTask.value

        // Save #1 finished with 1 element, but viewModel must still be dirty and have scheduled save #2.
        #expect(await spy.saveCount == 1)
        #expect(vm.hasUnsavedChanges)
        #expect(vm.hasScheduledAutosaveTimer)

        // Wait for trailing save #2 to complete.
        await spy.setSaveDelay(0)
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(await spy.saveCount == 2)
        #expect(await spy.savedElementCounts == [1, 2])
        #expect(!vm.hasUnsavedChanges)
        #expect(!vm.hasScheduledAutosaveTimer)
    }

    @Test("Manual-only autosave mode never schedules timers until flushed or saved")
    @MainActor
    func manualModeNeverSchedulesTimer() async throws {
        let spy = SpyWorkspaceClient()
        let vm = WorkspaceViewModel(
            userDefaults: makeIsolatedDefaults(),
            initialClient: spy,
            autosaveDelayOverrideNanoseconds: 30_000_000
        )
        await vm.bootstrapIfNeeded()
        vm.autosaveInterval = .off

        vm.sceneStore.addElement(ExcalidrawElement.makeRectangle(id: "manual-1", x: 0, y: 0, width: 40, height: 40))
        #expect(vm.hasUnsavedChanges)
        #expect(!vm.hasScheduledAutosaveTimer)

        try await Task.sleep(nanoseconds: 80_000_000)
        #expect(await spy.saveCount == 0)

        await vm.flushPendingAutosave()
        #expect(await spy.saveCount == 1)
        #expect(!vm.hasUnsavedChanges)
    }

    @Test("Autosave status badge and last-saved timestamp initialize on open and refresh on save")
    @MainActor
    func statusBadgeAndLastSavedTimestampLifecycle() async throws {
        let spy = SpyWorkspaceClient()
        let vm = WorkspaceViewModel(
            userDefaults: makeIsolatedDefaults(),
            initialClient: spy,
            autosaveDelayOverrideNanoseconds: 30_000_000
        )

        #expect(vm.isAutosaveEnabled)
        #expect(vm.autosaveStatusBadgeText == "Auto-Save On (5s)")
        #expect(vm.lastSavedAt == nil)
        #expect(vm.formattedLastSavedTimestamp() == nil)

        // Opening an existing saved scene hydrates `lastSavedAt` from `SceneMeta.updatedAt`.
        await vm.bootstrapIfNeeded()
        let initialSavedAt = try #require(vm.lastSavedAt)
        #expect(initialSavedAt == Date(timeIntervalSince1970: 1))
        let initialFormatted = try #require(vm.formattedLastSavedTimestamp())
        #expect(!initialFormatted.isEmpty)

        // Turning Auto-Save off updates status badge immediately.
        vm.autosaveInterval = .off
        #expect(!vm.isAutosaveEnabled)
        #expect(vm.autosaveStatusBadgeText == "Auto-Save Off")
        vm.autosaveInterval = .twoSeconds
        #expect(vm.isAutosaveEnabled)
        #expect(vm.autosaveStatusBadgeText == "Auto-Save On (2s)")

        // Editing and saving refreshes `lastSavedAt`, formatted timestamp, and cached `SceneMeta.updatedAt`.
        let beforeSave = Date()
        vm.sceneStore.addElement(ExcalidrawElement.makeRectangle(id: "ts-1", x: 10, y: 10, width: 60, height: 40))
        #expect(vm.hasUnsavedChanges)
        #expect(vm.autosaveStatusSummary.contains("Unsaved changes"))

        await vm.performSaveNow(force: false)
        #expect(!vm.hasUnsavedChanges)
        #expect(!vm.hasScheduledAutosaveTimer)

        let refreshedSavedAt = try #require(vm.lastSavedAt)
        #expect(refreshedSavedAt >= beforeSave.addingTimeInterval(-1))
        #expect(vm.currentSceneMeta?.updatedAt == 1)

        // Second edit + save verifies `currentSceneMeta.updatedAt` advances in-memory.
        vm.sceneStore.addElement(ExcalidrawElement.makeRectangle(id: "ts-2", x: 90, y: 10, width: 60, height: 40))
        await vm.performSaveNow(force: false)
        #expect(vm.currentSceneMeta?.updatedAt == 2)

        let sameDayFormatted = try #require(vm.formattedLastSavedTimestamp(referenceDate: refreshedSavedAt))
        let fullFormatted = try #require(vm.formattedLastSavedFullTimestamp)
        #expect(!sameDayFormatted.isEmpty)
        #expect(!fullFormatted.isEmpty)
        #expect(vm.autosaveStatusSummary.contains("Auto-Save On (2s)"))
        #expect(vm.autosaveStatusSummary.contains("Last saved"))
    }
}
