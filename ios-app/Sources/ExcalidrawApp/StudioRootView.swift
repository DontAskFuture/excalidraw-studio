import CoreText
import ExcalidrawCore
import ExcalidrawRenderer
import ExcalidrawSync
import SwiftUI
import UniformTypeIdentifiers

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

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
    @ObservedObject private var aiChat: AIChatViewModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var systemColorScheme

    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    @State private var showInspector: Bool = true
    @State private var showCodeSheet: Bool = false
    @State private var showSettingsSheet: Bool = false
    @State private var showAutosavePopover: Bool = false

    // Sidebar modal prompt state
    @State private var promptAction: SidebarPromptAction?
    @State private var promptText: String = ""
    @State private var dropTargetedProjectSlug: String?

    public init(viewModel: WorkspaceViewModel) {
        self.viewModel = viewModel
        self._sceneStore = ObservedObject(wrappedValue: viewModel.sceneStore)
        self._aiChat = ObservedObject(wrappedValue: viewModel.aiChat)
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
        .preferredColorScheme(viewModel.appearanceMode.preferredColorScheme)
        .onAppear {
            viewModel.syncEffectiveDarkMode(systemColorScheme: systemColorScheme)
        }
        .onChange(of: systemColorScheme) { _, newScheme in
            viewModel.syncEffectiveDarkMode(systemColorScheme: newScheme)
        }
        .onChange(of: viewModel.appearanceMode) { _, _ in
            viewModel.syncEffectiveDarkMode(systemColorScheme: systemColorScheme)
        }
        .task {
            await viewModel.bootstrapIfNeeded()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background || newPhase == .inactive {
                Task {
                    await viewModel.flushPendingAutosave()
                }
            }
        }
        .sheet(isPresented: $showCodeSheet) {
            CodeSyncSheetView(viewModel: viewModel)
                .preferredColorScheme(viewModel.appearanceMode.preferredColorScheme)
        }
        .sheet(isPresented: $showSettingsSheet) {
            SettingsSheetView(viewModel: viewModel)
                .preferredColorScheme(viewModel.appearanceMode.preferredColorScheme)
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
        HStack(spacing: 0) {
            ZStack {
                // 1. 120Hz ProMotion Metal GPU Canvas
                MetalCanvasView(
                    sceneStore: sceneStore,
                    gridMode: viewModel.gridMode,
                    isDarkMode: viewModel.effectiveDarkMode,
                    hiddenElementIDs: viewModel.inlineTextSession?.textElementID.map { [$0] } ?? [],
                    isInlineTextEditing: viewModel.inlineTextSession != nil,
                    isAIChatEnabled: aiChat.isEnabled,
                    isLassoQuoteActive: aiChat.isEnabled && aiChat.isLassoQuoteActive,
                    highlightedQuoteRect: aiChat.highlightedQuoteRect,
                    applePencilOnlyDrawing: viewModel.applePencilOnlyDrawing,
                    onViewportSizeChanged: { size in
                        viewModel.viewportSize = size
                    },
                    onRequestTextEdit: { scenePoint, element in
                        viewModel.beginTextEdit(at: scenePoint, targetElement: element)
                    },
                    onPencilDoubleTap: {
                        viewModel.handlePencilDoubleTap()
                    },
                    onCopySelection: {
                        _ = viewModel.copySelectedElements()
                    },
                    onCutSelection: {
                        _ = viewModel.cutSelectedElements()
                    },
                    onPasteClipboard: { targetPoint in
                        _ = viewModel.pasteFromClipboard(at: targetPoint)
                    },
                    canPasteClipboard: {
                        viewModel.canPasteFromClipboard
                    },
                    onLassoQuoteCompleted: { points in
                        aiChat.captureLassoQuote(points: points, from: viewModel)
                    },
                    onLassoQuoteCancelled: {
                        aiChat.cancelLassoQuoteMode()
                    },
                    onQuoteSelectionInAI: {
                        aiChat.quoteCurrentSelection(from: viewModel)
                    },
                    onStartLassoQuoteMode: {
                        aiChat.toggleLassoQuoteMode()
                    }
                )
                .ignoresSafeArea(edges: [.bottom])

                // 2. Transparent ~9ms PencilKit Ink Overlay (active ONLY for Freedraw tool on iOS/iPadOS)
                #if canImport(UIKit)
                PencilKitInkOverlay(
                    isActive: sceneStore.activeTool == .freedraw && viewModel.inlineTextSession == nil && !aiChat.isLassoQuoteActive,
                    pencilOnly: viewModel.applePencilOnlyDrawing,
                    strokeColorHex: sceneStore.activeStrokeColor,
                    strokeWidth: sceneStore.activeStrokeWidth,
                    opacity: sceneStore.activeOpacity,
                    camera: sceneStore.camera,
                    onCommitElement: { freedrawElement in
                        sceneStore.addElement(freedrawElement, select: false)
                    }
                )
                .allowsHitTesting(sceneStore.activeTool == .freedraw && viewModel.inlineTextSession == nil && !aiChat.isLassoQuoteActive)
                .ignoresSafeArea(edges: [.bottom])
                #endif

                // 3. Direct On-Canvas Inline Text Editor (matches web Excalidraw centered in-shape editing)
                if let session = viewModel.inlineTextSession {
                    InlineTextEditorOverlay(
                        session: Binding(
                            get: { viewModel.inlineTextSession ?? session },
                            set: { viewModel.inlineTextSession = $0 }
                        ),
                        camera: sceneStore.camera,
                        canvasBackgroundHex: sceneStore.document.appState.viewBackgroundColor,
                        isDarkMode: viewModel.effectiveDarkMode,
                        onCommit: { viewModel.commitInlineTextEdit() }
                    )
                    .ignoresSafeArea(edges: [.bottom])
                }

                // 4. Floating HUD Chrome (Top Dock, Inspector, Lasso Banner, Status Badges)
                VStack(spacing: 0) {
                    topHUDBar
                        .padding(.top, 10)
                        .padding(.horizontal, 12)

                    if aiChat.isEnabled && aiChat.isLassoQuoteActive {
                        HStack(spacing: 8) {
                            Image(systemName: "lasso.badge.sparkles")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                            Text("Draw a circle around any region to quote into AI Chat")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                            Button("Cancel") {
                                aiChat.cancelLassoQuoteMode()
                            }
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.white.opacity(0.22), in: Capsule())
                            .foregroundStyle(.white)
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(StudioPalette.accentColor, in: Capsule())
                        .shadow(color: StudioPalette.accentColor.opacity(0.35), radius: 8, y: 3)
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                    }

                    HStack(alignment: .top) {
                        if showInspector {
                            InspectorView(
                                sceneStore: sceneStore,
                                gridMode: $viewModel.gridMode,
                                isDarkMode: viewModel.effectiveDarkMode,
                                defaultCanvasBackgroundHex: viewModel.defaultCanvasBackgroundHex,
                                onStyleChanged: { viewModel.scheduleDebouncedAutosave() },
                                onCopySelection: { _ = viewModel.copySelectedElements() },
                                onPasteClipboard: { _ = viewModel.pasteFromClipboard() },
                                onSetDefaultBackground: { viewModel.defaultCanvasBackgroundHex = $0 },
                                onQuoteSelectionInAI: aiChat.isEnabled ? { aiChat.quoteCurrentSelection(from: viewModel) } : nil
                            )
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
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if aiChat.isEnabled && aiChat.isDrawerOpen {
                AIChatDrawerView(
                    workspaceVM: viewModel,
                    aiChat: aiChat,
                    onOpenSettings: { showSettingsSheet = true }
                )
                .frame(width: 370)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showInspector)
        .animation(.easeInOut(duration: 0.2), value: aiChat.isDrawerOpen)
        .animation(.easeInOut(duration: 0.16), value: aiChat.isLassoQuoteActive)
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
                    } else if viewModel.hasUnsavedChanges {
                        Circle()
                            .fill(StudioPalette.warningOrange)
                            .frame(width: 7, height: 7)
                    }
                }
                .help(viewModel.autosaveStatusSummary)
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
                    viewModel.toggleDarkMode()
                } label: {
                    Label(
                        viewModel.effectiveDarkMode ? "Light Mode" : "Dark Mode",
                        systemImage: viewModel.effectiveDarkMode ? "sun.max.fill" : "moon.fill"
                    )
                }
                .help(viewModel.effectiveDarkMode ? "Switch to Light Mode (⌥⌘D)" : "Switch to Dark Mode (⌥⌘D)")

                Button {
                    showInspector.toggle()
                } label: {
                    Label("Inspector", systemImage: "slider.horizontal.3")
                }
                .help("Toggle Style Inspector")

                Button {
                    if !aiChat.isEnabled {
                        aiChat.isEnabled = true
                    } else {
                        aiChat.isDrawerOpen.toggle()
                    }
                } label: {
                    Label(
                        "AI Chat",
                        systemImage: (aiChat.isEnabled && aiChat.isDrawerOpen) ? "sparkles.rectangle.stack.fill" : "sparkles"
                    )
                }
                .help(
                    !aiChat.isEnabled
                        ? "Enable & Open AI Chat Drawer (disable anytime in Settings)"
                        : (aiChat.isDrawerOpen ? "Hide AI Chat Drawer (⇧⌘L)" : "Show AI Chat Drawer (⇧⌘L)")
                )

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
                onDeleteSelection: { sceneStore.deleteElements(ids: sceneStore.selectedElementIDs) },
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
                if sceneStore.activeTool == .line || sceneStore.activeTool == .arrow {
                    Text("• Click for multi-point · Double-click / ↵ to finish")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else if sceneStore.selectedElements.count == 1,
                          let sel = sceneStore.selectedElements.first,
                          (sel.type == .line || sel.type == .arrow) {
                    Text("• Drag + midpoints to curve · ⌫ Delete")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                autosaveStatusMenu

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
    }

    private var autosaveStatusMenu: some View {
        Button {
            showAutosavePopover.toggle()
        } label: {
            HStack(spacing: 5) {
                if viewModel.isSaving {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.65)
                        .frame(width: 10, height: 10)
                } else if viewModel.hasUnsavedChanges {
                    Circle()
                        .fill(StudioPalette.warningOrange)
                        .frame(width: 7, height: 7)
                } else if viewModel.isAutosaveEnabled {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(StudioPalette.liveGreen)
                } else {
                    Image(systemName: "pause.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }

                Text(viewModel.autosaveStatusBadgeText)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(viewModel.isAutosaveEnabled ? .primary : .secondary)

                if viewModel.isSaving {
                    Text("• Saving…")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                } else if viewModel.hasUnsavedChanges {
                    Text("• Unsaved")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(StudioPalette.warningOrange)
                    if let savedTs = viewModel.formattedLastSavedTimestamp() {
                        Text("· Last \(savedTs)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                } else if let savedTs = viewModel.formattedLastSavedTimestamp() {
                    Text("• Saved \(savedTs)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                } else {
                    Text("• Not saved yet")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(viewModel.autosaveStatusSummary)
        .popover(isPresented: $showAutosavePopover, arrowEdge: .bottom) {
            autosavePopoverContent
        }
    }

    private var autosavePopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: viewModel.isAutosaveEnabled ? "checkmark.circle.fill" : "pause.circle.fill")
                    .foregroundStyle(viewModel.isAutosaveEnabled ? StudioPalette.liveGreen : .secondary)
                Text(viewModel.autosaveStatusBadgeText)
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Last Saved")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                if let fullTimestamp = viewModel.formattedLastSavedFullTimestamp {
                    Text(fullTimestamp)
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                } else {
                    Text("Not saved yet")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }

            Button {
                showAutosavePopover = false
                Task {
                    await viewModel.performSaveNow(force: true)
                }
            } label: {
                HStack {
                    Label("Save Now", systemImage: "square.and.arrow.down")
                    Spacer()
                    Text("⌘S")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.8))
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(StudioPalette.accentColor)
            .controlSize(.small)
            .disabled(viewModel.selectedSceneSlug == nil || viewModel.isSaving)

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Text("Auto-Save Interval")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)

                ForEach(AutosaveInterval.allCases) { option in
                    Button {
                        viewModel.autosaveInterval = option
                        showAutosavePopover = false
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: viewModel.autosaveInterval == option ? "checkmark" : "")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(StudioPalette.accentColor)
                                .frame(width: 14)
                            Text(option.displayName)
                                .font(.system(size: 12))
                            Spacer()
                        }
                        .padding(.vertical, 3)
                        .padding(.horizontal, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(viewModel.autosaveInterval == option ? StudioPalette.accentColor.opacity(0.12) : Color.clear)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .frame(width: 230)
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

// MARK: - Direct On-Canvas Inline Text Editor (Web Excalidraw Parity)

private struct InlineTextEditorOverlay: View {
    @Binding var session: InlineTextEditSession
    let camera: CanvasCamera
    let canvasBackgroundHex: String
    let isDarkMode: Bool
    let onCommit: () -> Void

    var body: some View {
        let zoom = CGFloat(max(camera.zoom, 0.1))
        let scaledFontSize = max(CGFloat(session.fontSize) * zoom, 6.0)
        let layout = computeOverlayGeometry(zoom: zoom, scaledFontSize: scaledFontSize)
        let displayTextColorHex = isDarkMode ? ColorParser.darkModeHex(session.textColorHex) : session.textColorHex
        let displayBackgroundHex = isDarkMode ? ColorParser.darkModeHex(canvasBackgroundHex) : canvasBackgroundHex

        ZStack(alignment: .topLeading) {
            // Transparent click/tap-outside catcher commits seamlessly like web Excalidraw.
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {
                    onCommit()
                }

            DirectCanvasTextEditor(
                text: $session.text,
                fontFamily: session.fontFamily,
                fontSize: scaledFontSize,
                textColorHex: displayTextColorHex,
                textAlign: session.textAlign,
                centerVertically: layout.centerVertically,
                onCommit: onCommit
            )
            .frame(width: layout.size.width, height: layout.size.height)
            .background {
                if layout.drawsArrowPill {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color(studioHex: displayBackgroundHex).opacity(0.92))
                }
            }
            .rotationEffect(Angle(radians: session.containerAngle))
            .position(x: layout.center.x, y: layout.center.y)
        }
    }

    private struct OverlayGeometry {
        let center: CGPoint
        let size: CGSize
        let centerVertically: Bool
        let drawsArrowPill: Bool
    }

    private func computeOverlayGeometry(zoom: CGFloat, scaledFontSize: CGFloat) -> OverlayGeometry {
        let lineHeight = scaledFontSize * 1.25
        let sampleText = session.text.isEmpty ? "M" : (session.text.hasSuffix("\n") ? session.text + " " : session.text)
        let dummyColor = ColorParser.cgColor(from: SIMD4<Float>(0, 0, 0, 1))
        let attr = ExcalidrawTypography.attributedString(
            text: sampleText,
            fontFamily: session.fontFamily,
            fontSize: scaledFontSize,
            color: dummyColor,
            textAlign: session.textAlign.rawValue,
            lineHeightMultiplier: 1.25
        )

        if let bounds = session.containerBounds, let containerType = session.containerType {
            let padding = WorkspaceViewModel.containerInnerPadding(for: containerType, bounds: bounds)
            let innerSceneW = max(bounds.width - padding.padX * 2.0, 20.0)
            let innerSceneH = max(bounds.height - padding.padY * 2.0, 16.0)
            let screenW = max(innerSceneW * zoom, 32.0)
            let measured = ExcalidrawTypography.measure(attributedString: attr, maxWidth: screenW)
            let screenH = max(innerSceneH * zoom, measured.height + lineHeight * 0.4, lineHeight * 1.4)
            let center = camera.sceneToScreen(CGPoint(x: bounds.midX, y: bounds.midY))
            return OverlayGeometry(
                center: center,
                size: CGSize(width: screenW, height: screenH),
                centerVertically: true,
                drawsArrowPill: false
            )
        }

        if session.containerElementID != nil {
            // Arrow / line midpoint label
            let measured = ExcalidrawTypography.measure(attributedString: attr, maxWidth: nil)
            let screenW = max(measured.width + 28.0, 96.0)
            let screenH = max(measured.height + 10.0, lineHeight * 1.4)
            let center = camera.sceneToScreen(session.scenePoint)
            return OverlayGeometry(
                center: center,
                size: CGSize(width: screenW, height: screenH),
                centerVertically: true,
                drawsArrowPill: true
            )
        }

        // Standalone canvas text anchored at top-left `scenePoint`
        let measured = ExcalidrawTypography.measure(attributedString: attr, maxWidth: nil)
        let screenW = max(measured.width + 32.0, 140.0)
        let screenH = max(measured.height + lineHeight * 0.6, lineHeight * 1.6)
        let origin = camera.sceneToScreen(session.scenePoint)
        return OverlayGeometry(
            center: CGPoint(x: origin.x + screenW * 0.5, y: origin.y + screenH * 0.5),
            size: CGSize(width: screenW, height: screenH),
            centerVertically: false,
            drawsArrowPill: false
        )
    }
}

#if canImport(AppKit)

private final class ExcalidrawDirectNSTextView: NSTextView {
    var onCommit: (() -> Void)?
    var shouldCenterVertically: Bool = true

    override func cancelOperation(_ sender: Any?) {
        onCommit?()
    }

    override func keyDown(with event: NSEvent) {
        // Escape (53) or Cmd+Return commits and exits inline editing (matching web Excalidraw).
        if event.keyCode == 53 {
            onCommit?()
            return
        }
        if (event.keyCode == 36 || event.keyCode == 76) && event.modifierFlags.contains(.command) {
            onCommit?()
            return
        }
        super.keyDown(with: event)
        updateVerticalCentering()
    }

    override func didChangeText() {
        super.didChangeText()
        updateVerticalCentering()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateVerticalCentering()
    }

    func updateVerticalCentering() {
        guard let layoutManager, let textContainer else { return }
        layoutManager.ensureLayout(for: textContainer)
        let usedRect = layoutManager.usedRect(for: textContainer)
        let fallbackLineH = (font?.ascender ?? 16) - (font?.descender ?? -4) + (font?.leading ?? 4)
        let contentHeight = max(usedRect.height, fallbackLineH)
        let insetY: CGFloat = shouldCenterVertically ? max(0, floor((bounds.height - contentHeight) * 0.5)) : 0
        if abs(textContainerInset.height - insetY) > 0.5 {
            textContainerInset = NSSize(width: 0, height: insetY)
        }
    }
}

private struct DirectCanvasTextEditor: NSViewRepresentable {
    @Binding var text: String
    let fontFamily: Int
    let fontSize: CGFloat
    let textColorHex: String
    let textAlign: TextAlign
    let centerVertically: Bool
    let onCommit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> ExcalidrawDirectNSTextView {
        let textView = ExcalidrawDirectNSTextView(frame: .zero)
        textView.delegate = context.coordinator
        textView.onCommit = onCommit
        textView.shouldCenterVertically = centerVertically
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.focusRingType = .none
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isEditable = true
        textView.isSelectable = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isVerticallyResizable = false
        textView.isHorizontallyResizable = false
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.heightTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: 10_000, height: CGFloat.greatestFiniteMagnitude)
        applyStyling(to: textView)
        textView.string = text
        textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))

        // Take focus cleanly after SwiftUI mounts (winning focus over mouseDown clickCount == 2).
        DispatchQueue.main.async { [weak textView] in
            guard let textView else { return }
            textView.window?.makeFirstResponder(textView)
            textView.updateVerticalCentering()
        }
        return textView
    }

    func updateNSView(_ textView: ExcalidrawDirectNSTextView, context: Context) {
        context.coordinator.parent = self
        textView.onCommit = onCommit
        textView.shouldCenterVertically = centerVertically
        applyStyling(to: textView)
        if textView.string != text {
            let selection = textView.selectedRange()
            textView.string = text
            let maxLoc = (text as NSString).length
            textView.setSelectedRange(NSRange(location: min(selection.location, maxLoc), length: 0))
        }
        textView.updateVerticalCentering()
    }

    private func applyStyling(to textView: ExcalidrawDirectNSTextView) {
        let ctFont = ExcalidrawTypography.ctFont(family: fontFamily, size: fontSize)
        let nsFont = ctFont as NSFont
        let rgba = ColorParser.parseRGBA(textColorHex) ?? SIMD4<Float>(0.118, 0.118, 0.118, 1.0)
        let nsColor = NSColor(
            srgbRed: CGFloat(rgba.x),
            green: CGFloat(rgba.y),
            blue: CGFloat(rgba.z),
            alpha: CGFloat(rgba.w)
        )

        let paragraph = NSMutableParagraphStyle()
        let lineHeight = fontSize * 1.25
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.lineBreakMode = .byWordWrapping
        switch textAlign {
        case .center: paragraph.alignment = .center
        case .right: paragraph.alignment = .right
        case .left: paragraph.alignment = .left
        }

        textView.font = nsFont
        textView.textColor = nsColor
        textView.insertionPointColor = nsColor
        textView.alignment = paragraph.alignment
        textView.defaultParagraphStyle = paragraph
        textView.typingAttributes = [
            .font: nsFont,
            .foregroundColor: nsColor,
            .paragraphStyle: paragraph,
        ]
        if let storage = textView.textStorage, storage.length > 0 {
            storage.addAttributes(
                [
                    .font: nsFont,
                    .foregroundColor: nsColor,
                    .paragraphStyle: paragraph,
                ],
                range: NSRange(location: 0, length: storage.length)
            )
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: DirectCanvasTextEditor

        init(_ parent: DirectCanvasTextEditor) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            if parent.text != textView.string {
                parent.text = textView.string
            }
        }

        func textDidEndEditing(_ notification: Notification) {
            parent.onCommit()
        }
    }
}

#elseif canImport(UIKit)

private final class ExcalidrawDirectUITextView: UITextView {
    var onCommit: (() -> Void)?
    var shouldCenterVertically: Bool = true

    override var keyCommands: [UIKeyCommand]? {
        [
            UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(handleCommitKey)),
            UIKeyCommand(input: "\r", modifierFlags: .command, action: #selector(handleCommitKey)),
        ]
    }

    @objc private func handleCommitKey() {
        onCommit?()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateVerticalCentering()
    }

    func updateVerticalCentering() {
        guard shouldCenterVertically else {
            contentInset = .zero
            return
        }
        let fittingSize = sizeThatFits(CGSize(width: bounds.width, height: CGFloat.greatestFiniteMagnitude))
        let topOffset = max(0, floor((bounds.height - fittingSize.height) * 0.5))
        if abs(contentInset.top - topOffset) > 0.5 {
            contentInset = UIEdgeInsets(top: topOffset, left: 0, bottom: 0, right: 0)
        }
    }
}

private struct DirectCanvasTextEditor: UIViewRepresentable {
    @Binding var text: String
    let fontFamily: Int
    let fontSize: CGFloat
    let textColorHex: String
    let textAlign: TextAlign
    let centerVertically: Bool
    let onCommit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> UITextView {
        let textView = ExcalidrawDirectUITextView(frame: .zero)
        textView.delegate = context.coordinator
        textView.onCommit = onCommit
        textView.shouldCenterVertically = centerVertically
        textView.backgroundColor = .clear
        textView.isScrollEnabled = false
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.autocorrectionType = .default
        applyStyling(to: textView)
        textView.text = text

        DispatchQueue.main.async { [weak textView] in
            guard let textView else { return }
            textView.becomeFirstResponder()
            textView.updateVerticalCentering()
        }
        return textView
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.parent = self
        if let direct = uiView as? ExcalidrawDirectUITextView {
            direct.onCommit = onCommit
            direct.shouldCenterVertically = centerVertically
            applyStyling(to: direct)
            if direct.text != text {
                direct.text = text
            }
            direct.updateVerticalCentering()
        }
    }

    private func applyStyling(to textView: ExcalidrawDirectUITextView) {
        let ctFont = ExcalidrawTypography.ctFont(family: fontFamily, size: fontSize)
        let uiFont = ctFont as UIFont
        let rgba = ColorParser.parseRGBA(textColorHex) ?? SIMD4<Float>(0.118, 0.118, 0.118, 1.0)
        let uiColor = UIColor(
            red: CGFloat(rgba.x),
            green: CGFloat(rgba.y),
            blue: CGFloat(rgba.z),
            alpha: CGFloat(rgba.w)
        )
        let paragraph = NSMutableParagraphStyle()
        let lineHeight = fontSize * 1.25
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.lineBreakMode = .byWordWrapping
        switch textAlign {
        case .center: paragraph.alignment = .center
        case .right: paragraph.alignment = .right
        case .left: paragraph.alignment = .left
        }

        textView.font = uiFont
        textView.textColor = uiColor
        textView.tintColor = uiColor
        textView.textAlignment = paragraph.alignment
        textView.typingAttributes = [
            .font: uiFont,
            .foregroundColor: uiColor,
            .paragraphStyle: paragraph,
        ]
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: DirectCanvasTextEditor

        init(_ parent: DirectCanvasTextEditor) {
            self.parent = parent
        }

        func textViewDidChange(_ textView: UITextView) {
            if parent.text != textView.text {
                parent.text = textView.text ?? ""
            }
            if let direct = textView as? ExcalidrawDirectUITextView {
                direct.updateVerticalCentering()
            }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            parent.onCommit()
        }
    }
}

#endif
