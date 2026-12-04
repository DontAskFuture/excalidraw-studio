#if os(macOS)
import AppKit
import ExcalidrawApp
import ExcalidrawCore
import SwiftUI

@MainActor
final class ExcalidrawMacAppDelegate: NSObject, NSApplicationDelegate {
    weak var viewModel: WorkspaceViewModel?
    private var isFlushingBeforeTerminate: Bool = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillResignActive(_ notification: Notification) {
        guard let vm = viewModel, vm.hasUnsavedChanges else { return }
        Task {
            await vm.flushPendingAutosave()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // When idle (no unsaved edits), quit immediately with zero delay or disk I/O.
        guard let vm = viewModel, vm.hasUnsavedChanges, !isFlushingBeforeTerminate else {
            return .terminateNow
        }
        isFlushingBeforeTerminate = true
        Task { @MainActor in
            await vm.flushPendingAutosave()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct ExcalidrawStudioMacMain: App {
    @NSApplicationDelegateAdaptor(ExcalidrawMacAppDelegate.self) private var appDelegate
    @StateObject private var viewModel = WorkspaceViewModel()

    var body: some Scene {
        WindowGroup("Excalidraw Studio") {
            StudioRootView(viewModel: viewModel)
                .frame(minWidth: 960, minHeight: 620)
                .onAppear {
                    appDelegate.viewModel = viewModel
                }
        }
        .defaultSize(width: 1360, height: 860)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Scene") {
                    guard let projectSlug = viewModel.selectedProjectSlug ?? viewModel.projects.first?.slug else {
                        return
                    }
                    let sceneCount = (viewModel.projects.first(where: { $0.slug == projectSlug })?.scenes.count ?? 0) + 1
                    Task {
                        await viewModel.createScene(inProject: projectSlug, name: "Scene \(sceneCount)")
                    }
                }
                .keyboardShortcut("n", modifiers: .command)

                Button("Save Scene") {
                    Task {
                        await viewModel.performSaveNow(force: true)
                    }
                }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(viewModel.selectedSceneSlug == nil)

                Divider()

                Menu("Export Scene") {
                    ForEach(ExportFormat.allCases) { format in
                        Button(format.title) {
                            viewModel.triggerExport(format: format)
                        }
                    }
                }
            }

            CommandGroup(replacing: .undoRedo) {
                Button("Undo") {
                    viewModel.sceneStore.undo()
                }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(!viewModel.sceneStore.canUndo)

                Button("Redo") {
                    viewModel.sceneStore.redo()
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!viewModel.sceneStore.canRedo)
            }

            CommandGroup(after: .pasteboard) {
                Button("Duplicate Selection") {
                    _ = viewModel.sceneStore.duplicateSelectedElements()
                }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(viewModel.sceneStore.selectedElementIDs.isEmpty)

                Button("Delete Selection") {
                    viewModel.sceneStore.deleteElements(ids: viewModel.sceneStore.selectedElementIDs)
                }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(viewModel.sceneStore.selectedElementIDs.isEmpty)
            }

            CommandMenu("Tools") {
                toolMenuButton("Select (1 / V)", tool: .select, key: "1")
                toolMenuButton("Hand / Pan (H)", tool: .hand, key: "h")
                Divider()
                toolMenuButton("Rectangle (2 / R)", tool: .rectangle, key: "2")
                toolMenuButton("Diamond (3 / D)", tool: .diamond, key: "3")
                toolMenuButton("Ellipse (4 / O)", tool: .ellipse, key: "4")
                toolMenuButton("Arrow (5 / A)", tool: .arrow, key: "5")
                toolMenuButton("Line (6 / L)", tool: .line, key: "6")
                toolMenuButton("Freedraw / Pencil (7 / P)", tool: .freedraw, key: "7")
                toolMenuButton("Text (8 / T)", tool: .text, key: "8")
                Divider()
                toolMenuButton("Eraser (0 / E)", tool: .eraser, key: "0")
            }

            CommandMenu("Canvas") {
                Button("Zoom In") {
                    viewModel.zoomIn()
                }
                .keyboardShortcut("=", modifiers: .command)

                Button("Zoom Out") {
                    viewModel.zoomOut()
                }
                .keyboardShortcut("-", modifiers: .command)

                Button("Actual Size (100%)") {
                    viewModel.resetZoom()
                }
                .keyboardShortcut("0", modifiers: .command)

                Button("Fit Scene to Screen") {
                    viewModel.fitToContent()
                }
                .keyboardShortcut("1", modifiers: .command)
            }
        }
    }

    @ViewBuilder
    private func toolMenuButton(_ title: String, tool: ToolType, key: KeyEquivalent) -> some View {
        // Use Option-modified menu shortcuts so unmodified single-key shortcuts never hijack
        // TextEditor/TextField typing; bare Excalidraw keys (1-8, 0, V/H/R/D/O/A/L/P/T/E)
        // are handled directly by InteractiveMetalNSView.keyDown(with:) when the canvas has focus.
        Button(title) {
            viewModel.sceneStore.activeTool = tool
            if tool != .select {
                viewModel.sceneStore.clearSelection()
            }
        }
        .keyboardShortcut(key, modifiers: .option)
    }
}
#else
import ExcalidrawApp
import SwiftUI

@main
struct ExcalidrawStudioMacFallbackMain: App {
    @StateObject private var viewModel = WorkspaceViewModel()

    var body: some Scene {
        WindowGroup("Excalidraw Studio") {
            StudioRootView(viewModel: viewModel)
        }
    }
}
#endif
