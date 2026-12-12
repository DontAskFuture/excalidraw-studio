import ExcalidrawCore
import ExcalidrawRenderer
import SwiftUI

/// Reactive menu commands observing `SceneStore` directly so Undo, Redo, Duplicate, and Delete
/// always reflect the live selection and history state in real time.
public struct StudioEditCommands: Commands {
    @ObservedObject public var sceneStore: SceneStore

    public init(sceneStore: SceneStore) {
        self.sceneStore = sceneStore
    }

    public var body: some Commands {
        CommandGroup(replacing: .undoRedo) {
            Button("Undo") {
                sceneStore.undo()
            }
            .keyboardShortcut("z", modifiers: .command)
            .disabled(!sceneStore.canUndo)

            Button("Redo") {
                sceneStore.redo()
            }
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .disabled(!sceneStore.canRedo)
        }

        CommandGroup(after: .pasteboard) {
            Button("Duplicate Selection") {
                _ = sceneStore.duplicateSelectedElements()
            }
            .keyboardShortcut("d", modifiers: .command)
            .disabled(sceneStore.selectedElementIDs.isEmpty)

            Button("Delete Selection") {
                sceneStore.deleteElements(ids: sceneStore.selectedElementIDs)
            }
            #if os(macOS)
            .keyboardShortcut(.delete, modifiers: .command)
            #else
            .keyboardShortcut(.delete, modifiers: [])
            #endif
            .disabled(sceneStore.selectedElementIDs.isEmpty)
        }
    }
}

#if EXCALIDRAW_APP_ENTRY
@main
#endif
public struct ExcalidrawStudioApp: App {
    @StateObject private var viewModel = WorkspaceViewModel()

    public init() {}

    public var body: some Scene {
        WindowGroup("Excalidraw Studio") {
            StudioRootView(viewModel: viewModel)
        }
        .commands {
            CommandGroup(replacing: .saveItem) {
                Button("Save Scene") {
                    Task {
                        await viewModel.performSaveNow(force: true)
                    }
                }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(viewModel.selectedSceneSlug == nil)
            }

            StudioEditCommands(sceneStore: viewModel.sceneStore)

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
}
