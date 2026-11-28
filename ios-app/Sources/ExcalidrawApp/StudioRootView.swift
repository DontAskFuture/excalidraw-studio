import ExcalidrawCore
import ExcalidrawRenderer
import ExcalidrawSync
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Drag-and-Drop Scene Transfer Payload

struct SceneDragReference: Codable, Transferable, Sendable {
    let projectSlug: String
    let sceneSlug: String

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .json)
    }
}

// MARK: - StudioRootView

/// Primary native iPadOS / iOS `NavigationSplitView` workspace combining the project & scene
/// sidebar, 120Hz Metal GPU canvas, transient PencilKit Apple Pencil ink overlay, floating
/// Excalidraw tool dock, compact style inspector, inline text editor, code sync sheet, and settings.
public struct StudioRootView: View {
    @ObservedObject public var viewModel: WorkspaceViewModel
    @ObservedObject private var sceneStore: SceneStore

    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    @State private var showInspector: Bool = true
    @State private var showCodeSheet: Bool = false
    @State private var showSettingsSheet: Bool = false

    // Sidebar modal prompt state
    @State private var promptAction: SidebarPromptAction?
    @State private var promptText: String = ""
    @State private var dropTargetedProjectSlug: String?

    public init(viewModel: WorkspaceViewModel) {
        self.viewModel = viewModel
        self._sceneStore = ObservedObject(wrappedValue: viewModel.sceneStore)
    }

    private enum SidebarPromptAction: Identifiable {
        case createProject
        case renameProject(slug: String, currentName: String)
        case createScene(projectSlug: String)
        case renameScene(projectSlug: String, sceneSlug: String, currentName: String)

        var id: String {
            switch self {
            case .createProject: return "createProject"
            case .renameProject(let slug, _): return "renameProject:\(slug)"
            case .createScene(let slug): return "createScene:\(slug)"
            case .renameScene(let p, let s, _): return "renameScene:\(p):\(s)"
            }
        }

        var title: String {
            switch self {
            case .createProject: return "New Project"
            case .renameProject: return "Rename Project"
            case .createScene: return "New Scene"
            case .renameScene: return "Rename Scene"
            }
        }

        var placeholder: String {
            switch self {
            case .createProject, .renameProject: return "Project name"
            case .createScene, .renameScene: return "Scene name"
            }
        }

        var confirmLabel: String {
            switch self {
            case .createProject, .createScene: return "Create"
            case .renameProject, .renameScene: return "Rename"
            }
        }
    }

    public var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebarContent
        } detail: {
            canvasDetailWorkspace
        }
        .navigationSplitViewStyle(.balanced)
        .task {
            await viewModel.bootstrapIfNeeded()
        }
        .sheet(isPresented: $showCodeSheet) {
            CodeSyncSheetView(viewModel: viewModel)
        }
        .sheet(isPresented: $showSettingsSheet) {
            SettingsSheetView(viewModel: viewModel)
        }
        .sheet(item: $viewModel.shareSheetItem) { item in
            ActivityShareSheet(fileURL: item.url)
        }
        .alert(
            promptAction?.title ?? "",
            isPresented: Binding(
                get: { promptAction != nil },
                set: { if !$0 { promptAction = nil } }
            ),
            presenting: promptAction
        ) { action in
            TextField(action.placeholder, text: $promptText)
            Button(action.confirmLabel) {
                let submitted = promptText
                promptAction = nil
                handlePromptSubmit(action: action, text: submitted)
            }
            Button("Cancel", role: .cancel) {
                promptAction = nil
            }
        }
        .alert(
            "Studio Notice",
            isPresented: Binding(
                get: { viewModel.errorMessage != nil },
                set: { if !$0 { viewModel.errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                viewModel.errorMessage = nil
            }
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
    }

    // MARK: Sidebar (Projects & Scenes with Drag/Move)

    private var sidebarContent: some View {
        List {
            // Mode status banner
            Section {
                Button {
                    showSettingsSheet = true
                } label: {
                    HStack(spacing: 10) {
                        Circle()
                            .fill(modeStatusColor)
                            .frame(width: 9, height: 9)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(viewModel.workspaceMode.displayName)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.primary)
                            Text(sidebarModeSubtitle)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 2)
                }
                .buttonStyle(.plain)
            }

            if viewModel.projects.isEmpty && !viewModel.isLoading {
                ContentUnavailableView(
                    "No Projects Yet",
                    systemImage: "folder.badge.plus",
                    description: Text("Create a project to organize your Excalidraw scenes.")
                )
            } else {
                ForEach(viewModel.projects) { project in
                    Section {
                        if project.scenes.isEmpty {
                            Text("Drop a scene here or tap + to add one")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(project.scenes) { scene in
                                sceneRow(project: project, scene: scene)
                            }
                        }
                    } header: {
                        projectHeader(project)
                    }
                }
            }
        }
        .navigationTitle("Excalidraw Studio")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    promptText = ""
                    promptAction = .createProject
                } label: {
                    Label("New Project", systemImage: "folder.badge.plus")
                }
                .help("Create New Project")
            }

            ToolbarItem(placement: .automatic) {
                Button {
                    showSettingsSheet = true
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
                .help("Studio Settings")
            }
        }
    }

    private func projectHeader(_ project: ProjectSummary) -> some View {
        let isDropTarget = dropTargetedProjectSlug == project.slug
        return HStack(spacing: 6) {
            Image(systemName: "folder.fill")
                .font(.system(size: 11))
                .foregroundStyle(isDropTarget ? StudioPalette.accentColor : .secondary)
            Text(project.name)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(isDropTarget ? StudioPalette.accentColor : .primary)
                .lineLimit(1)
            Spacer()
            Button {
                promptText = ""
                promptAction = .createScene(projectSlug: project.slug)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(4)
            }
            .buttonStyle(.plain)
            .help("New Scene in \(project.name)")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isDropTarget ? StudioPalette.accentColor.opacity(0.16) : Color.clear)
        )
        .dropDestination(for: SceneDragReference.self) { items, _ in
            guard let dragged = items.first, dragged.projectSlug != project.slug else {
                return false
            }
            Task {
                await viewModel.moveScene(
                    fromProject: dragged.projectSlug,
                    scene: dragged.sceneSlug,
                    toProject: project.slug
                )
            }
            return true
        } isTargeted: { targeted in
            dropTargetedProjectSlug = targeted ? project.slug : (dropTargetedProjectSlug == project.slug ? nil : dropTargetedProjectSlug)
        }
        .contextMenu {
            Button {
                promptText = ""
                promptAction = .createScene(projectSlug: project.slug)
            } label: {
                Label("New Scene", systemImage: "doc.badge.plus")
            }

            Button {
                promptText = project.name
                promptAction = .renameProject(slug: project.slug, currentName: project.name)
            } label: {
                Label("Rename Project", systemImage: "pencil")
            }

            Divider()

            Button(role: .destructive) {
                Task {
                    await viewModel.deleteProject(slug: project.slug)
                }
            } label: {
                Label("Delete Project", systemImage: "trash")
            }
        }
    }

    private func sceneRow(project: ProjectSummary, scene: SceneMeta) -> some View {
        let isSelected = viewModel.selectedProjectSlug == project.slug && viewModel.selectedSceneSlug == scene.slug
        return Button {
            Task {
                await viewModel.openScene(project: project.slug, scene: scene.slug)
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isSelected ? "scribble.variable" : "doc.richtext")
                    .font(.system(size: 13))
                    .foregroundStyle(isSelected ? StudioPalette.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(scene.name)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? StudioPalette.accentColor : .primary)
                        .lineLimit(1)
                    if scene.updatedAt > 0 {
                        Text(formatRelativeTimestamp(scene.updatedAt))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? StudioPalette.accentColor.opacity(0.14) : Color.clear)
                .padding(.horizontal, 4)
        )
        .draggable(SceneDragReference(projectSlug: project.slug, sceneSlug: scene.slug))
        .contextMenu {
            Button {
                promptText = scene.name
                promptAction = .renameScene(
                    projectSlug: project.slug,
                    sceneSlug: scene.slug,
                    currentName: scene.name
                )
            } label: {
                Label("Rename Scene", systemImage: "pencil")
            }

            let otherProjects = viewModel.projects.filter { $0.slug != project.slug }
            if !otherProjects.isEmpty {
                Menu {
                    ForEach(otherProjects) { target in
                        Button(target.name) {
                            Task {
                                await viewModel.moveScene(
                                    fromProject: project.slug,
                                    scene: scene.slug,
                                    toProject: target.slug
                                )
                            }
                        }
                    }
                } label: {
                    Label("Move to Project", systemImage: "folder")
                }
            }

            Divider()

            Button(role: .destructive) {
                Task {
                    await viewModel.deleteScene(project: project.slug, scene: scene.slug)
                }
            } label: {
                Label("Delete Scene", systemImage: "trash")
            }
        }
    }

    // MARK: Canvas Workspace

    private var canvasDetailWorkspace: some View {
        ZStack {
            // 1. 120Hz ProMotion Metal GPU Canvas
            MetalCanvasView(
                sceneStore: sceneStore,
                gridMode: viewModel.gridMode,
                applePencilOnlyDrawing: viewModel.applePencilOnlyDrawing,
                onViewportSizeChanged: { size in
                    viewModel.viewportSize = size
                },
                onRequestTextEdit: { scenePoint, element in
                    viewModel.beginTextEdit(at: scenePoint, targetElement: element)
                },
                onPencilDoubleTap: {
                    viewModel.handlePencilDoubleTap()
                }
            )
            .ignoresSafeArea(edges: [.bottom])

            // 2. Transparent ~9ms PencilKit Ink Overlay (active ONLY for Freedraw tool on iOS/iPadOS)
            #if canImport(UIKit)
            PencilKitInkOverlay(
                isActive: sceneStore.activeTool == .freedraw && viewModel.inlineTextSession == nil,
                pencilOnly: viewModel.applePencilOnlyDrawing,
                strokeColorHex: sceneStore.activeStrokeColor,
                strokeWidth: sceneStore.activeStrokeWidth,
                opacity: sceneStore.activeOpacity,
                camera: sceneStore.camera,
                onCommitElement: { freedrawElement in
                    sceneStore.addElement(freedrawElement, select: false)
                }
            )
            .allowsHitTesting(sceneStore.activeTool == .freedraw && viewModel.inlineTextSession == nil)
            .ignoresSafeArea(edges: [.bottom])
            #endif

            // 3. Inline Text Editor Overlay
            if let session = viewModel.inlineTextSession {
                InlineTextEditorOverlay(
                    session: Binding(
                        get: { viewModel.inlineTextSession ?? session },
                        set: { viewModel.inlineTextSession = $0 }
                    ),
                    camera: sceneStore.camera,
                    viewportSize: viewModel.viewportSize,
                    onCommit: { viewModel.commitInlineTextEdit() },
                    onCancel: { viewModel.cancelInlineTextEdit() }
                )
            }

            // 4. Floating HUD Chrome (Top Dock, Inspector, Utility Controls, Status Badges)
            VStack(spacing: 0) {
                topHUDBar
                    .padding(.top, 10)
                    .padding(.horizontal, 12)

                HStack(alignment: .top) {
                    if showInspector {
                        InspectorView(sceneStore: sceneStore) {
                            viewModel.scheduleDebouncedAutosave()
                        }
                        .padding(.leading, 12)
                        .padding(.top, 10)
                        .transition(.move(edge: .leading).combined(with: .opacity))
                    }
                    Spacer()
                }

                Spacer()

                bottomStatusBar
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showInspector)
        .animation(.easeInOut(duration: 0.22), value: viewModel.liveSyncIndicatorText)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 6) {
                    Text(viewModel.activeSceneTitle)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                    if viewModel.isSaving {
                        ProgressView()
                            .controlSize(.mini)
                    } else if sceneStore.isDirty {
                        Circle()
                            .fill(StudioPalette.warningOrange)
                            .frame(width: 7, height: 7)
                            .help("Unsaved changes")
                    }
                }
            }

            ToolbarItemGroup(placement: .automatic) {
                if let badgeText = viewModel.liveSyncIndicatorText {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(StudioPalette.liveGreen)
                            .frame(width: 7, height: 7)
                        Text(badgeText)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(StudioPalette.liveGreen)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(StudioPalette.liveGreen.opacity(0.14), in: Capsule())
                }

                Button {
                    showInspector.toggle()
                } label: {
                    Label("Inspector", systemImage: "slider.horizontal.3")
                }
                .help("Toggle Style Inspector")

                Button {
                    viewModel.refreshCodeFromCanvas()
                    showCodeSheet = true
                } label: {
                    Label("Diagram Code", systemImage: "chevron.left.forwardslash.chevron.right")
                }
                .help("Mermaid / PlantUML Live Code Editor")

                Menu {
                    ForEach(ExportFormat.allCases) { format in
                        Button(format.title) {
                            viewModel.triggerExport(format: format)
                        }
                    }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .help("Share / Export Scene")

                Button {
                    showSettingsSheet = true
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
                #if os(macOS)
                .help("Workspace & Canvas Settings")
                #else
                .help("Workspace & Apple Pencil Settings")
                #endif
            }
        }
    }

    private var topHUDBar: some View {
        HStack {
            Spacer(minLength: 0)
            ToolbarDockView(
                sceneStore: sceneStore,
                onUndo: { sceneStore.undo() },
                onRedo: { sceneStore.redo() },
                onZoomIn: { viewModel.zoomIn() },
                onZoomOut: { viewModel.zoomOut() },
                onZoomReset: { viewModel.resetZoom() },
                onFitToContent: { viewModel.fitToContent() }
            )
            Spacer(minLength: 0)
        }
    }

    private var bottomStatusBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: sceneStore.activeTool.symbolName)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(StudioPalette.accentColor)
                Text(sceneStore.activeTool.displayName)
                    .font(.system(size: 11, weight: .semibold))
                if sceneStore.activeTool == .freedraw {
                    #if os(macOS)
                    Text("• Metal 120Hz")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(StudioPalette.accentColor)
                    #else
                    Text("• PencilKit 120Hz")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(StudioPalette.accentColor)
                    #endif
                }
                Text("• \(sceneStore.document.activeElements.count) elements")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))

            Spacer()

            if viewModel.workspaceMode == .remote {
                HStack(spacing: 5) {
                    Circle()
                        .fill(modeStatusColor)
                        .frame(width: 7, height: 7)
                    Text(viewModel.liveSyncState == .connected ? "SSE Live" : viewModel.liveSyncState.rawValue.capitalized)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
            }
        }
    }

    // MARK: Helpers

    private var modeStatusColor: Color {
        if viewModel.workspaceMode == .local {
            return StudioPalette.accentColor
        }
        switch viewModel.liveSyncState {
        case .connected: return StudioPalette.liveGreen
        case .connecting, .reconnecting: return StudioPalette.warningOrange
        case .disconnected: return StudioPalette.dangerRed
        }
    }

    private var sidebarModeSubtitle: String {
        if viewModel.workspaceMode == .local {
            return "Atomic local / iCloud Files"
        }
        return viewModel.remoteServerURL
    }

    private func handlePromptSubmit(action: SidebarPromptAction, text: String) {
        Task {
            switch action {
            case .createProject:
                await viewModel.createProject(name: text)
            case .renameProject(let slug, _):
                await viewModel.renameProject(slug: slug, newName: text)
            case .createScene(let projectSlug):
                await viewModel.createScene(inProject: projectSlug, name: text)
            case .renameScene(let projectSlug, let sceneSlug, _):
                await viewModel.renameScene(project: projectSlug, scene: sceneSlug, newName: text)
            }
        }
    }

    private func formatRelativeTimestamp(_ epochSeconds: UInt64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(epochSeconds))
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: - Inline Text Editor Overlay

private struct InlineTextEditorOverlay: View {
    @Binding var session: InlineTextEditSession
    let camera: CanvasCamera
    let viewportSize: CGSize
    let onCommit: () -> Void
    let onCancel: () -> Void

    @FocusState private var isFocused: Bool

    var body: some View {
        let screenPoint = camera.sceneToScreen(session.scenePoint)
        let boxWidth: CGFloat = 240
        let boxHeight: CGFloat = 112
        let clampedX = min(max(screenPoint.x, boxWidth * 0.5 + 16), max(viewportSize.width - boxWidth * 0.5 - 16, boxWidth * 0.5 + 16))
        let clampedY = min(max(screenPoint.y, boxHeight * 0.5 + 80), max(viewportSize.height - boxHeight * 0.5 - 24, boxHeight * 0.5 + 80))

        ZStack {
            // Tap outside commits the inline text edit cleanly.
            Color.black.opacity(0.06)
                .ignoresSafeArea()
                .onTapGesture {
                    onCommit()
                }

            VStack(spacing: 8) {
                TextEditor(text: $session.text)
                    .font(.system(size: max(14, min(CGFloat(session.fontSize), 26))))
                    .focused($isFocused)
                    .frame(height: 62)
                    .padding(6)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))

                HStack {
                    Button("Cancel", role: .cancel, action: onCancel)
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                    Button("Done", action: onCommit)
                        .font(.system(size: 12, weight: .semibold))
                        .buttonStyle(.borderedProminent)
                        .tint(StudioPalette.accentColor)
                }
            }
            .padding(10)
            .frame(width: boxWidth)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(StudioPalette.accentColor.opacity(0.6), lineWidth: 1.5)
            )
            .shadow(color: Color.black.opacity(0.18), radius: 14, x: 0, y: 6)
            .position(x: clampedX, y: clampedY)
        }
        .onAppear {
            isFocused = true
        }
    }
}
