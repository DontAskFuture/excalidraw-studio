import ExcalidrawAI
import ExcalidrawCore
import SwiftUI

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Dedicated collapsible right-side AI Chat & Long-Term Memory ("Dreaming") drawer.
/// Only mounted when `aiChat.isEnabled && aiChat.isDrawerOpen`.
public struct AIChatDrawerView: View {
    @ObservedObject public var workspaceVM: WorkspaceViewModel
    @ObservedObject public var aiChat: AIChatViewModel
    @ObservedObject private var sceneStore: SceneStore
    public var onOpenSettings: () -> Void

    @State private var showConversationList: Bool = false
    @State private var showModelPopover: Bool = false
    @State private var showLinkSessionPopover: Bool = false
    @State private var renamingSummary: AIConversationSummary?
    @State private var renameDraft: String = ""
    @State private var draftProjectMemory: String = ""
    @State private var draftGlobalMemory: String = ""
    @State private var expandedThinkingIDs: Set<String> = []

    public init(
        workspaceVM: WorkspaceViewModel,
        aiChat: AIChatViewModel,
        onOpenSettings: @escaping () -> Void
    ) {
        self.workspaceVM = workspaceVM
        self.aiChat = aiChat
        self._sceneStore = ObservedObject(wrappedValue: workspaceVM.sceneStore)
        self.onOpenSettings = onOpenSettings
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            if aiChat.activeTab == .chat {
                chatTabBody
            } else {
                memoryTabBody
            }
        }
        .background(.regularMaterial)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(width: 1)
        }
        .onAppear {
            syncMemoryDrafts()
        }
        .onChange(of: aiChat.memorySnapshot) { _, _ in
            syncMemoryDrafts()
        }
        .alert(
            "Rename Conversation",
            isPresented: Binding(
                get: { renamingSummary != nil },
                set: { if !$0 { renamingSummary = nil } }
            ),
            presenting: renamingSummary
        ) { target in
            TextField("Conversation title", text: $renameDraft)
            Button("Rename") {
                let title = renameDraft
                renamingSummary = nil
                Task { await aiChat.renameConversation(id: target.id, newTitle: title) }
            }
            Button("Cancel", role: .cancel) {
                renamingSummary = nil
            }
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 8) {
            Picker("", selection: $aiChat.activeTab) {
                ForEach(AIChatDrawerTab.allCases) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 150)

            Spacer(minLength: 4)

            Button {
                onOpenSettings()
            } label: {
                HStack(spacing: 4) {
                    Circle()
                        .fill(providerStatusColor)
                        .frame(width: 6, height: 6)
                    Text(aiChat.settings.providerKind.shortBadgeName)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.06), in: Capsule())
            }
            .buttonStyle(.plain)
            .help("Configure AI Provider & API Keys")

            Button {
                aiChat.isDrawerOpen = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(Color.primary.opacity(0.05), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Close AI Chat Drawer (⇧⌘L)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private var providerStatusColor: Color {
        switch aiChat.providerHealth?.status {
        case .healthy: return StudioPalette.liveGreen
        case .unauthenticated, .unconfigured: return StudioPalette.warningOrange
        case .unavailable: return StudioPalette.dangerRed
        case nil: return .secondary
        }
    }

    // MARK: - Chat Tab

    private var chatTabBody: some View {
        VStack(spacing: 0) {
            conversationBar
            Divider()

            if showConversationList {
                conversationListDrawer
                Divider()
            }

            if let err = aiChat.errorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(StudioPalette.warningOrange)
                    Text(err)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                    Spacer()
                    Button {
                        aiChat.errorMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(StudioPalette.warningOrange.opacity(0.10))
            }

            messageFeed
            Divider()
            composerArea
        }
    }

    private var conversationBar: some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    showConversationList.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: (aiChat.activeConversation?.summary.isExternallyLinked == true) ? "link" : "bubble.left.and.bubble.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(StudioPalette.accentColor)
                    Text(aiChat.activeConversation?.summary.title ?? "New Conversation")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    Image(systemName: showConversationList ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            if aiChat.settings.providerKind.isCodingAgentCLI {
                Button {
                    showLinkSessionPopover.toggle()
                    if showLinkSessionPopover {
                        Task { await aiChat.refreshExternalSessions() }
                    }
                } label: {
                    Image(systemName: "link.badge.plus")
                        .font(.system(size: 11.5, weight: .semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Link an existing \(aiChat.settings.providerKind.shortBadgeName) conversation (no duplicate history)")
                .popover(isPresented: $showLinkSessionPopover, arrowEdge: .bottom) {
                    linkExternalSessionPopover
                }
            }

            if let count = Optional(aiChat.conversations.count), count > 0 {
                Text("\(count)")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.06), in: Capsule())
            }

            Button {
                guard let proj = workspaceVM.selectedProjectSlug else { return }
                showConversationList = false
                Task {
                    await aiChat.startNewConversation(
                        projectSlug: proj,
                        sceneSlug: workspaceVM.selectedSceneSlug,
                        sceneName: workspaceVM.activeSceneTitle
                    )
                }
            } label: {
                Label("New", systemImage: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(StudioPalette.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))
                    .foregroundStyle(StudioPalette.accentColor)
            }
            .buttonStyle(.plain)
            .help("Start New Conversation")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private var conversationListDrawer: some View {
        VStack(spacing: 6) {
            TextField("Search conversations…", text: $aiChat.conversationSearchQuery)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11))
                .padding(.horizontal, 10)
                .padding(.top, 6)

            if aiChat.filteredConversations.isEmpty {
                Text("No conversations in this project yet.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 10)
            } else {
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(aiChat.filteredConversations) { summary in
                            let isSelected = summary.id == aiChat.activeConversation?.id
                            HStack(spacing: 6) {
                                if summary.pinned {
                                    Image(systemName: "pin.fill")
                                        .font(.system(size: 9))
                                        .foregroundStyle(StudioPalette.accentColor)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(summary.title)
                                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                                        .lineLimit(1)
                                    HStack(spacing: 4) {
                                        if summary.isExternallyLinked, let badge = summary.linkedProvider?.shortBadgeName {
                                            Label(badge, systemImage: "link")
                                                .font(.system(size: 9.5, weight: .semibold))
                                                .foregroundStyle(StudioPalette.accentColor)
                                        }
                                        if let scene = summary.primarySceneName {
                                            Text(scene)
                                                .lineLimit(1)
                                        }
                                        if summary.messageCount > 0 {
                                            Text("· \(summary.messageCount) msg\(summary.messageCount == 1 ? "" : "s")")
                                        }
                                    }
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 4)

                                Menu {
                                    if let cmd = summary.resumeCLICommand {
                                        Button {
                                            aiChat.copyResumeCommand(for: summary)
                                        } label: {
                                            Label("Copy `\(cmd)`", systemImage: "terminal")
                                        }
                                        Divider()
                                    }
                                    Button {
                                        Task { await aiChat.togglePinConversation(id: summary.id) }
                                    } label: {
                                        Label(summary.pinned ? "Unpin" : "Pin", systemImage: summary.pinned ? "pin.slash" : "pin")
                                    }
                                    Button {
                                        renameDraft = summary.title
                                        renamingSummary = summary
                                    } label: {
                                        Label("Rename", systemImage: "pencil")
                                    }
                                    Divider()
                                    Button(role: .destructive) {
                                        Task { await aiChat.deleteConversation(id: summary.id) }
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                } label: {
                                    Image(systemName: "ellipsis")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 20, height: 20)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 7)
                                    .fill(isSelected ? StudioPalette.accentColor.opacity(0.14) : Color.clear)
                            )
                            .contentShape(Rectangle())
                            .onTapGesture {
                                showConversationList = false
                                Task { await aiChat.selectConversation(summary, workspaceVM: workspaceVM) }
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
                .frame(maxHeight: 190)
            }
        }
        .background(Color.primary.opacity(0.025))
    }

    private var linkExternalSessionPopover: some View {
        let agentName = aiChat.settings.providerKind.shortBadgeName
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Link Existing \(agentName) Chat", systemImage: "link.badge.plus")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button {
                    Task { await aiChat.refreshExternalSessions() }
                } label: {
                    if aiChat.isLoadingExternalSessions {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11))
                    }
                }
                .buttonStyle(.plain)
            }

            TextField("Filter by title or session ID…", text: $aiChat.externalSessionSearchQuery)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11))

            if aiChat.isLoadingExternalSessions && aiChat.externalSessions.isEmpty {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Loading \(agentName) conversations…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 10)
            } else if aiChat.filteredExternalSessions.isEmpty {
                Text("No matching \(agentName) conversations found.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 10)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(aiChat.filteredExternalSessions.prefix(40)) { session in
                            Button {
                                showLinkSessionPopover = false
                                Task { await aiChat.linkExternalSession(session, workspaceVM: workspaceVM) }
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(session.title)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .lineLimit(1)
                                    HStack(spacing: 5) {
                                        Text(String(session.sessionID.prefix(8)))
                                            .font(.system(size: 10, design: .monospaced))
                                        if let ts = session.updatedAt {
                                            Text("· \(Date(timeIntervalSince1970: ts).formatted(date: .abbreviated, time: .shortened))")
                                        }
                                    }
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 7))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 240)
            }

            Text("Linked chats load history natively from \(agentName) with zero duplicate transcripts.")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(width: 300)
    }

    private var messageFeed: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    let messages = aiChat.activeConversation?.messages ?? []
                    if aiChat.isLoadingExternalHistory && messages.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Loading conversation from \(aiChat.activeConversation?.summary.linkedProvider?.shortBadgeName ?? aiChat.settings.providerKind.shortBadgeName)…")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 20)
                    } else if messages.isEmpty && !aiChat.isStreaming {
                        emptyChatPlaceholder
                    } else {
                        ForEach(messages) { message in
                            messageRow(message)
                                .id(message.id)
                        }
                        if aiChat.isStreaming {
                            streamingBubble
                                .id("streaming-live")
                        }
                    }
                }
                .padding(12)
            }
            .onChange(of: aiChat.activeConversation?.messages.count ?? 0) { _, _ in
                if let lastID = aiChat.activeConversation?.messages.last?.id {
                    withAnimation(.easeOut(duration: 0.18)) {
                        proxy.scrollTo(lastID, anchor: .bottom)
                    }
                }
            }
            .onChange(of: aiChat.streamingText) { _, _ in
                if aiChat.isStreaming {
                    proxy.scrollTo("streaming-live", anchor: .bottom)
                }
            }
        }
    }

    private var emptyChatPlaceholder: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(StudioPalette.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Diagram AI Assistant")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Understands “\(workspaceVM.activeSceneTitle)”, your project scenes, and long-term memory.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Quick Prompts")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)

                quickPromptChip("Review this architecture for bottlenecks and single points of failure")
                quickPromptChip("Suggest missing components and propose a diagram update")
                quickPromptChip("Explain how the elements in this scene connect end-to-end")
            }

            HStack(spacing: 6) {
                Image(systemName: "lasso.badge.sparkles")
                    .font(.system(size: 12))
                    .foregroundStyle(StudioPalette.accentColor)
                Text("Tip: Circle any area with **Circle Quote** or select shapes + **Quote** to attach exact diagram regions.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(8)
            .background(StudioPalette.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
        .padding(.vertical, 8)
    }

    private func quickPromptChip(_ prompt: String) -> some View {
        Button {
            aiChat.draftText = prompt
            Task { await aiChat.sendMessage(in: workspaceVM) }
        } label: {
            Text(prompt)
                .font(.system(size: 11))
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func messageRow(_ message: AIChatMessage) -> some View {
        VStack(alignment: message.role == .user ? .trailing : .leading, spacing: 6) {
            if !message.quotes.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(message.quotes) { quote in
                            quoteChip(quote, removable: false)
                        }
                    }
                }
            }

            if let thinking = message.thinking, !thinking.isEmpty {
                let isExpanded = expandedThinkingIDs.contains(message.id)
                VStack(alignment: .leading, spacing: 4) {
                    Button {
                        if isExpanded {
                            expandedThinkingIDs.remove(message.id)
                        } else {
                            expandedThinkingIDs.insert(message.id)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                            Text("Reasoning")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)

                    if isExpanded {
                        Text(thinking)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .padding(8)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                            .textSelection(.enabled)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                markdownText(message.content)
                    .font(.system(size: 12.5))
                    .textSelection(.enabled)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(
                        message.isError
                            ? StudioPalette.dangerRed.opacity(0.12)
                            : (message.role == .user
                                ? StudioPalette.accentColor.opacity(0.16)
                                : Color.primary.opacity(0.05))
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(
                        message.isError
                            ? StudioPalette.dangerRed.opacity(0.35)
                            : (message.role == .user
                                ? StudioPalette.accentColor.opacity(0.3)
                                : Color.primary.opacity(0.07)),
                        lineWidth: 1
                    )
            )
            .frame(maxWidth: .infinity, alignment: message.role == .user ? .trailing : .leading)

            // One-click Apply-to-Canvas Proposal Cards
            ForEach(message.proposals) { proposal in
                proposalCard(proposal, messageID: message.id)
            }
        }
    }

    private var streamingBubble: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                Text("Thinking with \(aiChat.settings.providerKind.shortBadgeName)…")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            if !aiChat.streamingThinking.isEmpty {
                Text(aiChat.streamingThinking)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                    .padding(6)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 7))
            }
            if !aiChat.streamingText.isEmpty {
                markdownText(aiChat.streamingText)
                    .font(.system(size: 12.5))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func proposalCard(_ proposal: CanvasEditProposal, messageID: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: proposal.status == .applied ? "checkmark.circle.fill" : "wand.and.stars")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(proposal.status == .applied ? StudioPalette.liveGreen : StudioPalette.accentColor)
                Text(proposal.title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                if proposal.status == .applied {
                    Text("Applied")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(StudioPalette.liveGreen)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(StudioPalette.liveGreen.opacity(0.14), in: Capsule())
                } else if proposal.status == .dismissed {
                    Text("Dismissed")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }

            Text(proposal.summary)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            HStack(spacing: 6) {
                if proposal.status == .pending {
                    Button {
                        aiChat.applyProposal(messageID: messageID, proposalID: proposal.id, in: workspaceVM)
                    } label: {
                        Label("Apply to Canvas", systemImage: "checkmark")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(StudioPalette.accentColor)
                    .controlSize(.small)

                    if !proposal.affectedElementIDs.isEmpty {
                        Button {
                            aiChat.highlightProposalTargets(proposal, in: workspaceVM)
                        } label: {
                            Label("Highlight", systemImage: "scope")
                                .font(.system(size: 11))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Spacer()

                    Button {
                        aiChat.dismissProposal(messageID: messageID, proposalID: proposal.id)
                    } label: {
                        Text("Dismiss")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                } else if proposal.status == .applied {
                    Button {
                        aiChat.undoAppliedProposal(messageID: messageID, proposalID: proposal.id, in: workspaceVM)
                    } label: {
                        Label("Undo", systemImage: "arrow.uturn.backward")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!sceneStore.canUndo)
                    Spacer()
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(StudioPalette.accentColor.opacity(proposal.status == .applied ? 0.05 : 0.09))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    (proposal.status == .applied ? StudioPalette.liveGreen : StudioPalette.accentColor).opacity(0.28),
                    lineWidth: 1
                )
        )
    }

    private func quoteChip(_ quote: DiagramQuote, removable: Bool) -> some View {
        HStack(spacing: 5) {
            if let pngData = aiChat.quoteCropCache[quote.id],
               let thumb = platformImage(from: pngData) {
                thumb
                    .resizable()
                    .scaledToFill()
                    .frame(width: 22, height: 18)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
            } else {
                Image(systemName: quote.kind == .lassoRegion ? "lasso" : "selection.pin.in.out")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(StudioPalette.accentColor)
            }

            Text(quote.label)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)

            if removable {
                Button {
                    aiChat.removePendingQuote(id: quote.id)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(StudioPalette.accentColor.opacity(0.12), in: Capsule())
        .overlay(Capsule().strokeBorder(StudioPalette.accentColor.opacity(0.28), lineWidth: 1))
        .contentShape(Capsule())
        .onTapGesture {
            aiChat.focusQuoteOnCanvas(quote, in: workspaceVM)
        }
        .help("Click to locate “\(quote.label)” on canvas")
    }

    // MARK: - Composer

    private var composerArea: some View {
        VStack(alignment: .leading, spacing: 7) {
            // Context + Quick Quote Action Row
            HStack(spacing: 6) {
                Button {
                    aiChat.toggleLassoQuoteMode()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "lasso.badge.sparkles")
                            .font(.system(size: 11, weight: .semibold))
                        Text(aiChat.isLassoQuoteActive ? "Circling…" : "Circle Quote")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        aiChat.isLassoQuoteActive ? StudioPalette.accentColor : Color.primary.opacity(0.06),
                        in: Capsule()
                    )
                    .foregroundStyle(aiChat.isLassoQuoteActive ? Color.white : Color.primary)
                }
                .buttonStyle(.plain)
                .help("Draw a circle around any canvas region to quote it into chat")

                Button {
                    aiChat.quoteCurrentSelection(from: workspaceVM)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "quote.opening")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Selection")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(sceneStore.selectedElementIDs.isEmpty)
                .opacity(sceneStore.selectedElementIDs.isEmpty ? 0.45 : 1.0)
                .help("Quote currently selected diagram element(s) (⇧⌘K)")

                Spacer(minLength: 4)

                Button {
                    aiChat.settings.includeDiagramImage.toggle()
                } label: {
                    Image(systemName: aiChat.settings.includeDiagramImage ? "photo.fill" : "photo")
                        .font(.system(size: 11))
                        .foregroundStyle(aiChat.settings.includeDiagramImage ? StudioPalette.accentColor : .secondary)
                }
                .buttonStyle(.plain)
                .help(aiChat.settings.includeDiagramImage ? "Visual PNG diagram crops enabled" : "Text-only diagram context")
            }

            if !aiChat.pendingQuotes.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(aiChat.pendingQuotes) { quote in
                            quoteChip(quote, removable: true)
                        }
                    }
                }
            }

            HStack(alignment: .bottom, spacing: 6) {
                TextField("Ask about this diagram or propose edits…", text: $aiChat.draftText, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .lineLimit(1...5)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.primary.opacity(0.10), lineWidth: 1))
                    .onSubmit {
                        Task { await aiChat.sendMessage(in: workspaceVM) }
                    }

                if aiChat.isStreaming {
                    Button {
                        aiChat.stopStreaming()
                    } label: {
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: 24))
                            .foregroundStyle(StudioPalette.dangerRed)
                    }
                    .buttonStyle(.plain)
                    .help("Stop Generation")
                } else {
                    let canSend = !aiChat.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || !aiChat.pendingQuotes.isEmpty
                    Button {
                        Task { await aiChat.sendMessage(in: workspaceVM) }
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 24))
                            .foregroundStyle(canSend ? StudioPalette.accentColor : .secondary.opacity(0.4))
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .help("Send Message")
                }
            }

            HStack(spacing: 4) {
                Text("Context: \(workspaceVM.activeSceneTitle)")
                    .lineLimit(1)
                if !aiChat.memorySnapshot.projectMemory.isEmpty || !aiChat.memorySnapshot.globalMemory.isEmpty {
                    Text("· Memory")
                }
                Spacer(minLength: 4)

                Button {
                    showModelPopover.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(providerStatusColor)
                            .frame(width: 5, height: 5)
                        Text(aiChat.activeModelDisplayName)
                            .font(.system(size: 10.5, weight: .medium))
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .help("Switch LLM Model or Provider")
                .popover(isPresented: $showModelPopover, arrowEdge: .top) {
                    modelPickerPopover
                }
            }
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
        }
        .padding(10)
    }

    private var modelPickerPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Model & Provider")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button {
                    Task { await aiChat.refreshHealth() }
                } label: {
                    if aiChat.isCheckingHealth {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .medium))
                    }
                }
                .buttonStyle(.plain)
                .help("Refresh available models")

                Button {
                    showModelPopover = false
                    onOpenSettings()
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.plain)
                .help("Open AI Assistant Settings")
            }

            // Provider Switcher
            VStack(alignment: .leading, spacing: 4) {
                Text("Backend")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)

                Picker(
                    "Backend",
                    selection: Binding(
                        get: { aiChat.settings.providerKind },
                        set: { aiChat.selectProvider($0) }
                    )
                ) {
                    ForEach(AIProviderKind.availableOnCurrentPlatform) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                .labelsHidden()
            }

            // Model List
            VStack(alignment: .leading, spacing: 4) {
                Text("Model")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)

                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(aiChat.availableModelsForActiveProvider) { descriptor in
                            let isSelected = aiChat.settings.resolvedModelID == descriptor.id
                            Button {
                                aiChat.settings.modelID = descriptor.id
                                showModelPopover = false
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: isSelected ? "checkmark" : "")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(StudioPalette.accentColor)
                                        .frame(width: 12)
                                    Text(descriptor.displayName)
                                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    Text(descriptor.tier.rawValue)
                                        .font(.system(size: 9.5, weight: .medium))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.primary.opacity(0.06), in: Capsule())
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(isSelected ? StudioPalette.accentColor.opacity(0.14) : Color.clear)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 210)

                if aiChat.settings.providerKind.requiresAPIKey || aiChat.settings.providerKind == .codexCLI {
                    TextField("Custom model ID…", text: $aiChat.settings.modelID)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                        .padding(.top, 4)
                }
            }

            if aiChat.settings.providerKind == .antigravityACP || aiChat.settings.providerKind == .claudeCodeCLI {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Reasoning Effort")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)

                    Picker("Reasoning Effort", selection: $aiChat.settings.reasoningEffort) {
                        ForEach(AIReasoningEffort.allCases) { level in
                            Text(level.displayName).tag(level)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            }
        }
        .padding(12)
        .frame(width: 280)
    }

    // MARK: - Memory ("Dreaming") Tab

    private var memoryTabBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                // Dreaming Header Card
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label("Long-Term Memory", systemImage: "moon.stars.fill")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(StudioPalette.accentColor)
                        Spacer()
                        Button {
                            Task { await aiChat.runDreamNow(in: workspaceVM) }
                        } label: {
                            if aiChat.isDreaming {
                                HStack(spacing: 4) {
                                    ProgressView().controlSize(.mini)
                                    Text("Dreaming…").font(.system(size: 11, weight: .semibold))
                                }
                            } else {
                                Label("Dream Now", systemImage: "sparkles")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(StudioPalette.accentColor)
                        .controlSize(.small)
                        .disabled(aiChat.isDreaming || workspaceVM.selectedProjectSlug == nil)
                    }

                    Text("Mode: \(aiChat.settings.dreamMode.displayName)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

                    if let lastDreamed = aiChat.memorySnapshot.dreamState.lastDreamedAt {
                        let date = Date(timeIntervalSince1970: lastDreamed)
                        Text("Last dreamed: \(date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    if let status = aiChat.lastDreamStatus {
                        Text(status)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(StudioPalette.accentColor)
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Conversations & Memory Path")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .textCase(.uppercase)
                            Spacer()
                            #if os(macOS)
                            Button {
                                let url = aiChat.activeProjectAIDirectoryURL
                                try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                                NSWorkspace.shared.open(url)
                            } label: {
                                Label("Finder", systemImage: "folder")
                                    .font(.system(size: 10.5, weight: .medium))
                            }
                            .buttonStyle(.borderless)
                            #endif
                        }
                        Text(aiChat.activeProjectAIDirectoryURL.path)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .lineLimit(2)
                    }
                }
                .padding(10)
                .background(StudioPalette.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))

                // Editable Project MEMORY.md
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("Project Memory (MEMORY.md)")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .textCase(.uppercase)
                        Spacer()
                        Button("Save") {
                            Task {
                                await aiChat.saveEditedMemory(
                                    projectMemory: draftProjectMemory,
                                    globalMemory: draftGlobalMemory
                                )
                            }
                        }
                        .font(.system(size: 11, weight: .semibold))
                        .buttonStyle(.borderless)
                    }
                    TextEditor(text: $draftProjectMemory)
                        .font(.system(size: 11.5, design: .monospaced))
                        .frame(minHeight: 110, maxHeight: 180)
                        .padding(6)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
                }

                // Editable Global GLOBAL_MEMORY.md
                VStack(alignment: .leading, spacing: 5) {
                    Text("Global Preferences (GLOBAL_MEMORY.md)")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                    TextEditor(text: $draftGlobalMemory)
                        .font(.system(size: 11.5, design: .monospaced))
                        .frame(minHeight: 90, maxHeight: 150)
                        .padding(6)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
                }

                // Cached Scene Summaries
                if !aiChat.memorySnapshot.sceneSummaries.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Cached Project Scene Digests")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .textCase(.uppercase)
                        ForEach(
                            aiChat.memorySnapshot.sceneSummaries.values.sorted { $0.sceneName < $1.sceneName },
                            id: \.sceneSlug
                        ) { item in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.sceneName)
                                    .font(.system(size: 11.5, weight: .semibold))
                                Text(item.summary)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }

                // Recent Dream Log
                if !aiChat.memorySnapshot.dreamState.log.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Recent Dream Consolidations")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .textCase(.uppercase)
                        ForEach(aiChat.memorySnapshot.dreamState.log.prefix(6)) { entry in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.digest)
                                    .font(.system(size: 11.5, weight: .medium))
                                Text("\(Date(timeIntervalSince1970: entry.dreamedAt).formatted(date: .abbreviated, time: .shortened)) · \(entry.conversationsProcessed) chat(s)")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(7)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }
            .padding(12)
        }
    }

    // MARK: - Helpers

    private func syncMemoryDrafts() {
        draftProjectMemory = aiChat.memorySnapshot.projectMemory
        draftGlobalMemory = aiChat.memorySnapshot.globalMemory
    }

    private func markdownText(_ text: String) -> Text {
        if let attr = try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attr)
        }
        return Text(text)
    }

    private func platformImage(from pngData: Data) -> Image? {
        #if canImport(AppKit)
        guard let nsImage = NSImage(data: pngData) else { return nil }
        return Image(nsImage: nsImage)
        #elseif canImport(UIKit)
        guard let uiImage = UIImage(data: pngData) else { return nil }
        return Image(uiImage: uiImage)
        #else
        return nil
        #endif
    }
}
