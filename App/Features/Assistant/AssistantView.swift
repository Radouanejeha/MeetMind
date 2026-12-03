import AppKit
import MeetMindCore
import SwiftUI

struct AssistantView: View {
    @Bindable var model: AssistantViewModel
    @State private var renaming: Conversation?
    @State private var renameText = ""

    var body: some View {
        HSplitView {
            conversationList
                .frame(minWidth: 200, idealWidth: 240, maxWidth: 320)
            VStack(spacing: 0) {
                disclosureBanner
                transcript
                Divider()
                composer
            }
            .frame(minWidth: 380)
            sidePanel
                .frame(minWidth: 220, idealWidth: 260, maxWidth: 320)
        }
        .navigationTitle("Live AI Agent")
        .toolbar { toolbar }
        .task { await model.load() }
        .alert("Rename conversation", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Title", text: $renameText)
            Button("Rename") {
                if let c = renaming { Task { await model.rename(c, to: renameText) } }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: Sections

    private var conversationList: some View {
        List(selection: Binding(get: { model.selectedID }, set: { id in Task { await model.select(id) } })) {
            ForEach(model.conversations) { c in
                VStack(alignment: .leading, spacing: 2) {
                    Text(c.title).lineLimit(1)
                    Text(c.updatedAt, format: .dateTime.day().month().hour().minute())
                        .font(.caption).foregroundStyle(.secondary)
                }
                .tag(c.id)
                .contextMenu {
                    Button("Rename…") { renameText = c.title; renaming = c }
                    Button("Delete", role: .destructive) { Task { await model.delete(c) } }
                }
            }
        }
        .overlay {
            if model.conversations.isEmpty {
                ContentUnavailableView("No conversations", systemImage: "bubble.left.and.bubble.right",
                                       description: Text("Ask MeetMind a question to start."))
            }
        }
    }

    private var disclosureBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.shield").foregroundStyle(.green)
            Text("Local assistant. Prompts are processed by \(model.activeModel?.name ?? "a local model") through Ollama on this Mac.")
            Spacer()
        }
        .font(.caption)
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(.green.opacity(0.08))
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if model.messages.isEmpty && !model.isStreaming {
                        ContentUnavailableView("Ask MeetMind", systemImage: "sparkles",
                                               description: Text("Ask a business question. Numbers are never invented: MeetMind will tell you which data it needs."))
                            .padding(.top, 60)
                    }
                    ForEach(model.messages) { message in
                        MessageBubble(message: message, onSpeak: message.role == .assistant ? { model.speak(message) } : nil)
                    }
                    if model.isStreaming {
                        StreamingBubble(content: model.streamingContent, thinking: model.streamingThinking)
                            .id("streaming")
                    }
                    if let error = model.errorMessage {
                        ErrorBanner(message: error) { model.errorMessage = nil }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(20)
            }
            .onChange(of: model.streamingContent) { proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: model.messages.count) { proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Toggle(isOn: Binding(get: { model.speakReplies }, set: { on in Task { await model.setSpeakReplies(on) } })) {
                    Label("Speak replies", systemImage: "speaker.wave.2.fill").lineLimit(1)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .fixedSize()
                if model.isSpeaking {
                    Button { model.stopSpeaking() } label: { Label("Stop speaking", systemImage: "speaker.slash.fill").lineLimit(1) }
                        .controlSize(.small)
                        .fixedSize()
                }
                Text(model.voiceDescription).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.tail).layoutPriority(-1)
                Spacer(minLength: 8)
                ViewThatFits(in: .horizontal) {
                    Text("Tip: press Fn twice to dictate").font(.caption).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                    EmptyView()
                }
            }
            .frame(height: 22)
            if let warning = model.voiceWarning {
                Label(warning, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
            }
            composerInput
        }
        .padding(14)
    }

    private var composerInput: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField("Ask MeetMind…  (⌘↩ to send)", text: $model.draft, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...8)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
                .onSubmit { model.send() }
            if model.isStreaming {
                Button(role: .cancel) { model.stop() } label: { Label("Stop", systemImage: "stop.fill").lineLimit(1) }
                    .fixedSize()
                    .keyboardShortcut(".", modifiers: .command)
            } else {
                Button { model.send() } label: { Label("Send", systemImage: "arrow.up.circle.fill").lineLimit(1) }
                    .fixedSize()
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var sidePanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Card(title: "Session", systemImage: "info.circle") {
                    KeyValueRow(key: "Model", value: model.activeModel?.name ?? "—")
                    if let m = model.activeModel {
                        CapabilityChips(capabilities: m.capabilities)
                    }
                    if let last = model.messages.last(where: { $0.role == .assistant })?.metrics {
                        if let tps = last.tokensPerSecond { KeyValueRow(key: "Speed", value: String(format: "%.1f tok/s", tps)) }
                        if let total = last.totalMs { KeyValueRow(key: "Latency", value: String(format: "%.1f s", total / 1000)) }
                        if let p = last.promptTokens { KeyValueRow(key: "Prompt tokens", value: "\(p)") }
                    }
                }
                Card(title: "Knowledge", systemImage: "books.vertical") {
                    Toggle("Use knowledge bases", isOn: $model.useKnowledge)
                    if model.lastSources.isEmpty {
                        Text("Sources used for the last answer appear here.").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(Array(model.lastSources.enumerated()), id: \.offset) { i, p in
                        Button {
                            NSWorkspace.shared.open(URL(fileURLWithPath: p.path))
                        } label: {
                            Text("[\(i + 1)] \(p.citation)").font(.caption).multilineTextAlignment(.leading)
                        }
                        .buttonStyle(.link)
                    }
                }
            }
            .padding(12)
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            Picker("Model", selection: Binding(get: { model.activeModel?.name ?? "" }, set: { model.modelOverride = $0 })) {
                ForEach(model.availableModels) { m in Text(m.name).tag(m.name) }
            }
            .frame(width: 200)
            .disabled(model.isStreaming)
            if model.activeModel?.capabilities.contains(.thinking) == true {
                Toggle(isOn: $model.thinkingEnabled) { Label("Thinking", systemImage: "brain") }
                    .help("Let the model reason step by step before answering (slower).")
            }
            Toggle(isOn: Binding(get: { model.speakReplies }, set: { on in Task { await model.setSpeakReplies(on) } })) {
                Label("Speak replies", systemImage: "speaker.wave.2")
            }
            .help("Read completed answers aloud with the configured voice.")
            if model.isSpeaking {
                Button { model.stopSpeaking() } label: { Label("Stop speaking", systemImage: "speaker.slash") }
                    .keyboardShortcut(.escape, modifiers: [])
            }
            Button { model.newConversation() } label: { Label("New Conversation", systemImage: "square.and.pencil") }
                .disabled(model.isStreaming)
                .keyboardShortcut("n", modifiers: [.command, .shift])
        }
    }
}

private struct MessageBubble: View {
    let message: StoredMessage
    var onSpeak: (() -> Void)?

    var body: some View {
        let isUser = message.role == .user
        HStack {
            if isUser { Spacer(minLength: 80) }
            VStack(alignment: .leading, spacing: 6) {
                if let thinking = message.thinking, !thinking.isEmpty {
                    DisclosureGroup("Reasoning") {
                        Text(thinking).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    .font(.caption)
                }
                Text(markdown(message.content)).textSelection(.enabled)
                if message.stopped {
                    Text("Stopped").font(.caption2).foregroundStyle(.orange)
                }
                HStack(spacing: 8) {
                    if let m = message.metrics, let tps = m.tokensPerSecond {
                        Text("\(message.model ?? "") · \(m.outputTokens ?? 0) tokens · \(String(format: "%.1f", tps)) tok/s")
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                    if let onSpeak {
                        Button(action: onSpeak) { Image(systemName: "speaker.wave.2") }
                            .buttonStyle(.borderless).font(.caption).help("Read aloud")
                    }
                }
            }
            .padding(12)
            .background(isUser ? AnyShapeStyle(Color.accentColor.opacity(0.15)) : AnyShapeStyle(.background.secondary),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            if !isUser { Spacer(minLength: 80) }
        }
    }
}

private struct StreamingBubble: View {
    let content: String
    let thinking: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !thinking.isEmpty && content.isEmpty {
                Label("Reasoning…", systemImage: "brain").font(.caption).foregroundStyle(.secondary)
                Text(thinking.suffix(400)).font(.caption).foregroundStyle(.tertiary)
            }
            if content.isEmpty && thinking.isEmpty {
                ProgressView().controlSize(.small)
            } else if !content.isEmpty {
                Text(markdown(content))
            }
        }
        .padding(12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private func markdown(_ text: String) -> AttributedString {
    (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
        ?? AttributedString(text)
}
