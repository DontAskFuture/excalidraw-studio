import ExcalidrawCore
import ExcalidrawSync
import SwiftUI

/// Slide-over two-way Mermaid (`.mmd`) & PlantUML (`.puml`) live code editor sheet powered by
/// offline native Swift `DiagramCodeBridge` (no WebKit required).
public struct CodeSyncSheetView: View {
    @ObservedObject public var viewModel: WorkspaceViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var statusBanner: String?

    public init(viewModel: WorkspaceViewModel) {
        self.viewModel = viewModel
    }

    private var activeCodeBinding: Binding<String> {
        Binding(
            get: {
                viewModel.activeCodeFormat == .mermaid
                    ? viewModel.mermaidCode
                    : viewModel.plantUMLCode
            },
            set: { newValue in
                if viewModel.activeCodeFormat == .mermaid {
                    viewModel.mermaidCode = newValue
                } else {
                    viewModel.plantUMLCode = newValue
                }
                viewModel.scheduleLiveCodeAutoSyncIfEnabled()
            }
        )
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Format Picker + Auto-Sync Toggle
                HStack(spacing: 12) {
                    Picker("Format", selection: $viewModel.activeCodeFormat) {
                        Text("Mermaid (.mmd)").tag(DiagramCodeFormat.mermaid)
                        Text("PlantUML (.puml)").tag(DiagramCodeFormat.plantuml)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 280)

                    Spacer()

                    Toggle(isOn: $viewModel.liveCodeAutoSync) {
                        Label("Auto-Sync", systemImage: "bolt.horizontal.circle")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .help("Live Auto-Sync edits to canvas")

                    Text("Live")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(viewModel.liveCodeAutoSync ? StudioPalette.accentColor : .secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                Divider()

                // External change notice (when .mmd / .puml changed on disk / via MCP)
                if let externalChange = viewModel.externalCodeChangeNotice {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                            .foregroundStyle(StudioPalette.accentColor)
                        Text("Companion \(externalChange) file updated externally.")
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        Button("Apply to Canvas") {
                            Task {
                                let fmt: DiagramCodeFormat = externalChange == "plantuml" ? .plantuml : .mermaid
                                viewModel.activeCodeFormat = fmt
                                let ok = await viewModel.applyCodeToCanvas(format: fmt, fitCamera: true)
                                if ok {
                                    viewModel.externalCodeChangeNotice = nil
                                    statusBanner = "Canvas updated from external \(fmt.rawValue)"
                                }
                            }
                        }
                        .font(.system(size: 12, weight: .semibold))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(StudioPalette.accentColor.opacity(0.1))
                }

                // Error banner
                if let err = viewModel.codeSyncError {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(StudioPalette.dangerRed)
                        Text(err)
                            .font(.system(size: 12))
                            .foregroundStyle(StudioPalette.dangerRed)
                            .lineLimit(3)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(StudioPalette.dangerRed.opacity(0.1))
                } else if let statusBanner {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(StudioPalette.liveGreen)
                        Text(statusBanner)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(StudioPalette.liveGreen)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(StudioPalette.liveGreen.opacity(0.08))
                }

                // Monospace Code Editor
                TextEditor(text: activeCodeBinding)
                    .font(.system(size: 13, weight: .regular, design: .monospaced))
                    .autocorrectionDisabled(true)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                Divider()

                // Bottom Action Bar
                HStack(spacing: 10) {
                    Menu {
                        Button("Architecture Flowchart") {
                            insertTemplate(.architectureFlowchart)
                        }
                        Button("API Sequence Diagram") {
                            insertTemplate(.sequenceDiagram)
                        }
                        Button("Decision Workflow") {
                            insertTemplate(.decisionWorkflow)
                        }
                    } label: {
                        Label("Templates", systemImage: "doc.text")
                            .font(.system(size: 13, weight: .medium))
                    }

                    Button {
                        viewModel.refreshCodeFromCanvas()
                        statusBanner = "Regenerated code from canvas elements"
                    } label: {
                        Label("Pull from Canvas", systemImage: "arrow.down.doc")
                            .font(.system(size: 13, weight: .medium))
                    }

                    Spacer()

                    Button {
                        let exportFmt: ExportFormat = viewModel.activeCodeFormat == .mermaid ? .mermaid : .plantuml
                        viewModel.triggerExport(format: exportFmt)
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .help("Export Diagram Code")

                    Button {
                        Task {
                            let ok = await viewModel.applyCodeToCanvas(
                                format: viewModel.activeCodeFormat,
                                fitCamera: true
                            )
                            if ok {
                                statusBanner = "Applied to canvas"
                            }
                        }
                    } label: {
                        Label("Apply to Canvas", systemImage: "play.fill")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(StudioPalette.accentColor)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .navigationTitle("Diagram Code Sync")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 480)
        #endif
    }

    private enum StarterTemplate {
        case architectureFlowchart
        case sequenceDiagram
        case decisionWorkflow
    }

    private func insertTemplate(_ template: StarterTemplate) {
        switch (viewModel.activeCodeFormat, template) {
        case (.mermaid, .architectureFlowchart):
            viewModel.mermaidCode = """
            flowchart LR
                iPad[iPad Pro App] -->|REST + SSE| Server[Rust Studio Server]
                Agent[MCP AI Agent] -->|JSON-RPC| Server
                Server --> Store[(Projects & Scenes)]
            """
        case (.mermaid, .sequenceDiagram):
            viewModel.mermaidCode = """
            sequenceDiagram
                participant iPad
                participant Server
                participant MCP
                iPad->>Server: PUT /api/projects/default/scenes/main
                Server-->>MCP: SSE scene_updated
                MCP->>Server: update_scene_elements
                Server-->>iPad: SSE Live Sync
            """
        case (.mermaid, .decisionWorkflow):
            viewModel.mermaidCode = """
            flowchart TD
                Start([Start Sketch]) --> Choice{Sync Mode?}
                Choice -->|Offline| Local[Local / iCloud Drive]
                Choice -->|LAN / Tailscale| Remote[Mac Studio Server]
            """
        case (.plantuml, .architectureFlowchart):
            viewModel.plantUMLCode = """
            @startuml
            rectangle "iPad Pro App" as iPad
            rectangle "Rust Studio Server" as Server
            database "Projects & Scenes" as Store
            iPad --> Server : REST + SSE
            Server --> Store : Atomic Save
            @enduml
            """
        case (.plantuml, .sequenceDiagram):
            viewModel.plantUMLCode = """
            @startuml
            participant iPad
            participant Server
            participant MCP
            iPad -> Server : Save Scene
            Server --> MCP : Broadcast Event
            MCP -> Server : Update Diagram
            Server --> iPad : Live Sync
            @enduml
            """
        case (.plantuml, .decisionWorkflow):
            viewModel.plantUMLCode = """
            @startuml
            rectangle "Start Sketch" as Start
            hexagon "Sync Mode?" as Choice
            rectangle "Local / iCloud Drive" as Local
            rectangle "Mac Studio Server" as Remote
            Start --> Choice
            Choice --> Local : Offline
            Choice --> Remote : LAN / Tailscale
            @enduml
            """
        }
        viewModel.scheduleLiveCodeAutoSyncIfEnabled()
    }
}
