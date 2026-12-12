import ExcalidrawAI
import ExcalidrawCore
import ExcalidrawRenderer
import ExcalidrawSync
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Settings sheet for choosing Local/iCloud Drive vs Remote Mac Server (with connection test +
/// live SSE status indicator), Apple Pencil palm rejection, grid style, and scene export.
public struct SettingsSheetView: View {
    @ObservedObject public var viewModel: WorkspaceViewModel
    @ObservedObject private var aiChat: AIChatViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var draftMode: WorkspaceMode = .local
    @State private var draftServerURL: String = ""
    @State private var isTestingConnection: Bool = false
    @State private var connectionTestMessage: String?
    @State private var connectionTestSucceeded: Bool?
    @State private var draftAPIKey: String = ""

    public init(viewModel: WorkspaceViewModel) {
        self.viewModel = viewModel
        self._aiChat = ObservedObject(wrappedValue: viewModel.aiChat)
    }

    public var body: some View {
        NavigationStack {
            Form {
                // Workspace Storage / Sync Mode
                Section {
                    Picker("Workspace Mode", selection: $draftMode) {
                        ForEach(WorkspaceMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    if draftMode == .local {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("Offline Atomic Storage", systemImage: "icloud.and.arrow.up")
                                .font(.subheadline.weight(.medium))
                            Text("Stores scenes in Excalidraw Studio's native project layout with NSFileCoordinator for Apple Files & iCloud Drive compatibility.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let dataDir = viewModel.storageStatus?.dataDir, viewModel.workspaceMode == .local {
                                Text(dataDir)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .padding(.top, 2)

                                #if os(macOS)
                                Button {
                                    let url = URL(fileURLWithPath: dataDir, isDirectory: true)
                                    NSWorkspace.shared.open(url)
                                } label: {
                                    Label("Reveal Workspace in Finder", systemImage: "folder")
                                }
                                .padding(.top, 4)
                                #endif
                            }
                        }
                        .padding(.vertical, 4)

                        if viewModel.workspaceMode != .local {
                            Button("Switch to Local / iCloud Drive") {
                                Task {
                                    await viewModel.switchWorkspaceMode(to: .local)
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(StudioPalette.accentColor)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Mac Studio Server URL")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            TextField("http://192.168.1.42:3001", text: $draftServerURL)
                                .textFieldStyle(.roundedBorder)
                                .autocorrectionDisabled(true)
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                .keyboardType(.URL)
                                #endif
                                .font(.system(size: 13, design: .monospaced))

                            #if os(macOS)
                            Button {
                                draftServerURL = WorkspaceViewModel.defaultRemoteURL
                            } label: {
                                Label("Use Localhost (\(WorkspaceViewModel.defaultRemoteURL))", systemImage: "desktopcomputer")
                                    .font(.caption)
                            }
                            .buttonStyle(.link)
                            #endif

                            Text("Run `./start-studio.sh --host 0.0.0.0 --port 3001` on your Mac and enter its LAN IP or Tailscale hostname.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)

                        // Live SSE status row
                        HStack {
                            Text("Live SSE Stream")
                            Spacer()
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(sseStatusColor)
                                    .frame(width: 9, height: 9)
                                Text(sseStatusText)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(sseStatusColor)
                            }
                        }

                        // Test Connection & Apply buttons
                        HStack(spacing: 12) {
                            Button {
                                runConnectionTest()
                            } label: {
                                if isTestingConnection {
                                    HStack(spacing: 6) {
                                        ProgressView()
                                            .controlSize(.small)
                                        Text("Testing…")
                                    }
                                } else {
                                    Label("Test Connection", systemImage: "network")
                                }
                            }
                            .disabled(isTestingConnection || draftServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                            Spacer()

                            Button("Apply & Connect") {
                                Task {
                                    await viewModel.switchWorkspaceMode(to: .remote, serverURL: draftServerURL)
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(StudioPalette.accentColor)
                            .disabled(draftServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }

                        if let msg = connectionTestMessage {
                            HStack(spacing: 6) {
                                Image(systemName: connectionTestSucceeded == true ? "checkmark.circle.fill" : "xmark.octagon.fill")
                                    .foregroundStyle(connectionTestSucceeded == true ? StudioPalette.liveGreen : StudioPalette.dangerRed)
                                Text(msg)
                                    .font(.caption)
                                    .foregroundStyle(connectionTestSucceeded == true ? StudioPalette.liveGreen : StudioPalette.dangerRed)
                            }
                        }
                    }
                } header: {
                    Text("Workspace & Sync")
                }

                // Canvas / Apple Pencil Preferences
                Section {
                    #if !os(macOS)
                    Toggle(isOn: $viewModel.applePencilOnlyDrawing) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Apple Pencil Palm Rejection")
                            Text("When enabled, Apple Pencil draws & erases while fingers smoothly pan and pinch-zoom.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tint(StudioPalette.accentColor)
                    #endif

                    VStack(alignment: .leading, spacing: 6) {
                        Picker("Appearance", selection: $viewModel.appearanceMode) {
                            ForEach(StudioAppearanceMode.allCases) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        Text("Dark Mode applies Excalidraw's color-preserving dark theme to the UI and Metal canvas while keeping saved .excalidraw files 100% portable.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)

                    Picker("Canvas Grid", selection: $viewModel.gridMode) {
                        Text("None").tag(CanvasGridMode.none)
                        Text("Dots (Default)").tag(CanvasGridMode.dots)
                        Text("Lines").tag(CanvasGridMode.lines)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Default Board Background")
                            Spacer()
                            HStack(spacing: 6) {
                                defaultBgChip(hex: "#ffffff", label: "White")
                                defaultBgChip(hex: "#f8f9fa", label: "Light")
                                defaultBgChip(hex: "#fff9db", label: "Warm")
                                defaultBgChip(hex: "#e7f5ff", label: "Blue")
                                defaultBgChip(hex: "#ebfbee", label: "Mint")
                            }
                        }
                        Text("Default is Dots on a White board (#ffffff). New scenes inherit this background; change the current scene anytime in the Inspector.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)

                    VStack(alignment: .leading, spacing: 4) {
                        Picker("Autosave", selection: $viewModel.autosaveInterval) {
                            ForEach(AutosaveInterval.allCases) { option in
                                Text(option.displayName).tag(option)
                            }
                        }
                        HStack(spacing: 6) {
                            Image(systemName: viewModel.isAutosaveEnabled ? "checkmark.circle.fill" : "pause.circle.fill")
                                .font(.caption)
                                .foregroundStyle(viewModel.isAutosaveEnabled ? StudioPalette.liveGreen : .secondary)
                            if let savedTs = viewModel.formattedLastSavedFullTimestamp {
                                Text("\(viewModel.autosaveStatusBadgeText) · Last saved \(savedTs)")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            } else {
                                Text("\(viewModel.autosaveStatusBadgeText) · Not saved yet")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Text("Only runs while you have unsaved edits—zero timers or disk writes when idle. Also saves on ⌘S, scene switch, and app quit.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    #if os(macOS)
                    Text("Canvas Preferences")
                    #else
                    Text("Apple Pencil & Canvas")
                    #endif
                }

                // AI Assistant (Opt-In Toggle, agy ACP or Direct API Key, Long-Term Memory)
                Section {
                    Toggle(isOn: $aiChat.isEnabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Enable AI Chat in Drawing")
                            Text("When off, zero AI UI, background workers, or dreaming tasks run.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tint(StudioPalette.accentColor)

                    if aiChat.isEnabled {
                        Picker(
                            "LLM Backend",
                            selection: Binding(
                                get: { aiChat.settings.providerKind },
                                set: { aiChat.selectProvider($0) }
                            )
                        ) {
                            ForEach(AIProviderKind.availableOnCurrentPlatform) { kind in
                                Text(kind.displayName).tag(kind)
                            }
                        }

                        if aiChat.settings.providerKind.isCodingAgentCLI {
                            let cliName = aiChat.settings.providerKind.shortBadgeName
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(aiHealthColor)
                                    .frame(width: 8, height: 8)
                                Text(aiChat.providerHealth?.diagnosticMessage ?? "Ready to check \(aiChat.settings.providerKind.displayName)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button {
                                    Task { await aiChat.refreshHealth() }
                                } label: {
                                    if aiChat.isCheckingHealth {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Label("Check \(cliName)", systemImage: "arrow.clockwise")
                                            .font(.caption)
                                    }
                                }
                                .disabled(aiChat.isCheckingHealth)
                            }

                            Picker("Model", selection: $aiChat.settings.modelID) {
                                ForEach(aiChat.availableModelsForActiveProvider) { descriptor in
                                    Text(descriptor.displayName).tag(descriptor.id)
                                }
                            }

                            if aiChat.settings.providerKind == .codexCLI {
                                TextField("Custom model ID (optional)", text: $aiChat.settings.modelID)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12, design: .monospaced))
                            }

                            if aiChat.settings.providerKind == .antigravityACP || aiChat.settings.providerKind == .claudeCodeCLI {
                                Picker("Reasoning Effort", selection: $aiChat.settings.reasoningEffort) {
                                    ForEach(AIReasoningEffort.allCases) { level in
                                        Text(level.displayName).tag(level)
                                    }
                                }
                                .pickerStyle(.segmented)
                            }

                            TextField("Custom \(cliName) path (optional)", text: $aiChat.settings.customBinaryPath)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))
                        } else {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("API Key (Keychain)")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    if aiChat.hasAPIKey(for: aiChat.settings.providerKind) {
                                        Label("Saved", systemImage: "checkmark.shield.fill")
                                            .font(.caption)
                                            .foregroundStyle(StudioPalette.liveGreen)
                                    }
                                }
                                HStack(spacing: 8) {
                                    SecureField("Paste API key…", text: $draftAPIKey)
                                        .textFieldStyle(.roundedBorder)
                                        .font(.system(size: 12, design: .monospaced))
                                    Button("Save Key") {
                                        let toSave = draftAPIKey
                                        draftAPIKey = ""
                                        Task { await aiChat.saveAPIKey(toSave, for: aiChat.settings.providerKind) }
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(StudioPalette.accentColor)
                                    .disabled(draftAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                                    if aiChat.hasAPIKey(for: aiChat.settings.providerKind) {
                                        Button("Clear") {
                                            Task { await aiChat.saveAPIKey("", for: aiChat.settings.providerKind) }
                                        }
                                        .buttonStyle(.bordered)
                                    }
                                }
                            }

                            TextField("Model ID", text: $aiChat.settings.modelID)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))

                            if aiChat.settings.providerKind == .openAICompatibleAPI {
                                TextField("Base URL (OpenAI / OpenRouter / Ollama)", text: $aiChat.settings.apiBaseURL)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12, design: .monospaced))
                            }
                        }

                        Toggle("Include diagram & quote PNG crops", isOn: $aiChat.settings.includeDiagramImage)
                            .tint(StudioPalette.accentColor)

                        VStack(alignment: .leading, spacing: 4) {
                            Picker("Long-Term Memory (Dreaming)", selection: $aiChat.settings.dreamMode) {
                                ForEach(AIDreamMode.allCases) { mode in
                                    Text(mode.displayName).tag(mode)
                                }
                            }
                            Text("Consolidates durable decisions and style preferences into portable MEMORY.md files only after undreamed chats go idle (0% idle CPU).")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("AI Assistant")
                }

                // Export Active Scene
                Section {
                    ForEach(ExportFormat.allCases) { format in
                        Button {
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                viewModel.triggerExport(format: format)
                            }
                        } label: {
                            Label(format.title, systemImage: exportSymbol(for: format))
                        }
                    }
                } header: {
                    Text("Export “\(viewModel.activeSceneTitle)”")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Studio Settings")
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
            .onAppear {
                draftMode = viewModel.workspaceMode
                draftServerURL = viewModel.remoteServerURL
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 520)
        #endif
    }

    private func defaultBgChip(hex: String, label: String) -> some View {
        let isSelected = viewModel.defaultCanvasBackgroundHex.lowercased() == hex.lowercased()
        let displayHex = viewModel.effectiveDarkMode ? ColorParser.darkModeHex(hex) : hex
        return Button {
            viewModel.defaultCanvasBackgroundHex = hex
        } label: {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color(studioHex: displayHex))
                .frame(width: 22, height: 22)
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(
                            isSelected ? StudioPalette.accentColor : Color.primary.opacity(0.22),
                            lineWidth: isSelected ? 2.2 : 1
                        )
                )
        }
        .buttonStyle(.plain)
        .help("Default new scene background: \(label)")
    }

    private var aiHealthColor: Color {
        switch aiChat.providerHealth?.status {
        case .healthy: return StudioPalette.liveGreen
        case .unauthenticated, .unconfigured: return StudioPalette.warningOrange
        case .unavailable: return StudioPalette.dangerRed
        case nil: return .secondary
        }
    }

    private var sseStatusColor: Color {
        if viewModel.workspaceMode != .remote {
            return .secondary
        }
        switch viewModel.liveSyncState {
        case .connected: return StudioPalette.liveGreen
        case .connecting, .reconnecting: return StudioPalette.warningOrange
        case .disconnected: return StudioPalette.dangerRed
        }
    }

    private var sseStatusText: String {
        if viewModel.workspaceMode != .remote {
            return "Inactive (Local Mode)"
        }
        switch viewModel.liveSyncState {
        case .connected: return "Connected"
        case .connecting: return "Connecting…"
        case .reconnecting: return "Reconnecting…"
        case .disconnected: return "Disconnected"
        }
    }

    private func exportSymbol(for format: ExportFormat) -> String {
        switch format {
        case .excalidraw: return "doc.badge.gearshape"
        case .png: return "photo"
        case .svg: return "scribble.variable"
        case .mermaid: return "point.3.connected.trianglepath.dotted"
        case .plantuml: return "chevron.left.forwardslash.chevron.right"
        }
    }

    private func runConnectionTest() {
        isTestingConnection = true
        connectionTestMessage = nil
        connectionTestSucceeded = nil
        let targetURL = draftServerURL

        Task {
            let result = await viewModel.testRemoteConnection(urlString: targetURL)
            isTestingConnection = false
            switch result {
            case .success(let status):
                connectionTestSucceeded = true
                connectionTestMessage = "Connected! Server data dir: \(status.dataDir)"
            case .failure(let error):
                connectionTestSucceeded = false
                connectionTestMessage = error.localizedDescription
            }
        }
    }
}
