#if os(macOS)
import AppKit
import ExcalidrawApp
import ExcalidrawCore
import ExcalidrawRenderer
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
        guard let vm = viewModel, !isFlushingBeforeTerminate else {
            return .terminateNow
        }
        let needsSave = vm.hasUnsavedChanges
        let needsAIShutdown = vm.aiChat.isEnabled
        guard needsSave || needsAIShutdown else {
            return .terminateNow
        }
        isFlushingBeforeTerminate = true
        Task { @MainActor in
            if needsSave {
                await vm.flushPendingAutosave()
            }
            if needsAIShutdown {
                await vm.aiChat.shutdown()
            }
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

            StudioEditCommands(sceneStore: viewModel.sceneStore)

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

                Divider()

                Button(viewModel.effectiveDarkMode ? "Switch to Light Mode" : "Switch to Dark Mode") {
                    viewModel.toggleDarkMode()
                }
                .keyboardShortcut("d", modifiers: [.command, .option])

                Menu("Canvas Grid") {
                    Button("None") { viewModel.gridMode = .none }
                    Button("Dots") { viewModel.gridMode = .dots }
                    Button("Lines") { viewModel.gridMode = .lines }
                }

                if viewModel.aiChat.isEnabled {
                    Divider()

                    Button(viewModel.aiChat.isDrawerOpen ? "Hide AI Chat" : "Show AI Chat") {
                        viewModel.aiChat.isDrawerOpen.toggle()
                    }
                    .keyboardShortcut("l", modifiers: [.command, .shift])

                    Button("Quote Selection in AI Chat") {
                        viewModel.aiChat.quoteCurrentSelection(from: viewModel)
                    }
                    .keyboardShortcut("k", modifiers: [.command, .shift])
                    .disabled(viewModel.sceneStore.selectedElementIDs.isEmpty)

                    Button("Circle to Quote in AI Chat") {
                        viewModel.aiChat.toggleLassoQuoteMode()
                    }
                    .keyboardShortcut("q", modifiers: [.command, .shift])
                }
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
