import ExcalidrawCore
import SwiftUI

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
                .keyboardShortcut(.delete, modifiers: [])
                .disabled(viewModel.sceneStore.selectedElementIDs.isEmpty)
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
}
