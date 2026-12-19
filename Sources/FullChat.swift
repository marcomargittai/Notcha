// Notcha — the full chat: pull the open panel further down and the notch drops open
// into a large view with your recent chats on the left and the real conversation on the right.

import SwiftUI
import AppKit
import Combine

// MARK: - Transcript

struct HistoryMessage: Identifiable, Equatable {
    let id: Int
    var fromUser: Bool
    var text: String
}

/// Reads the conversation (your messages and Claude's replies, no tool noise) from a
/// Claude Code transcript, and keeps it live while the file changes.
final class TranscriptLoader: ObservableObject {
    static let shared = TranscriptLoader()

    @Published private(set) var messages: [HistoryMessage] = []
    @Published private(set) var loading = false
    /// The current chat's transcript has been read at least once (even if it had nothing to show).
    @Published private(set) var settled = false
    private(set) var path: String?
    private var mtime: Date?
    private var timer: Timer?
    private let queue = DispatchQueue(label: "claude-runs.transcript", qos: .userInitiated)

    /// Follow this chat's transcript (nil = none).
    func follow(_ run: Run?) {
        let p = run.flatMap { Self.transcriptPath(for: $0) }
        if p == path { return }
        path = p
        mtime = nil
        messages = []
        settled = (p == nil)
        reload()
    }

    func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1.2, repeats: true) { [weak self] _ in self?.reload() }
        t.tolerance = 0.3
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func reload() {
        guard let p = path,
              let m = (try? FileManager.default.attributesOfItem(atPath: p))?[.modificationDate] as? Date
        else { return }
        if m == mtime { return }
        mtime = m
        if messages.isEmpty { loading = true }
        queue.async { [weak self] in
            let msgs = Self.parse(path: p)
            DispatchQueue.main.async {
                guard let self, self.path == p else { return }
                self.loading = false
                self.settled = true
                if msgs != self.messages { self.messages = msgs }
            }
        }
    }

    static func transcriptPath(for r: Run) -> String? {
        if !r.transcriptPath.isEmpty, FileManager.default.fileExists(atPath: r.transcriptPath) { return r.transcriptPath }
        if r.isCodex { return codexTranscript(id: r.id) }
        // fall back to looking it up by session id
        let projects = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
        for d in (try? FileManager.default.contentsOfDirectory(atPath: projects.path)) ?? [] {
            let f = projects.appendingPathComponent(d).appendingPathComponent("\(r.id).jsonl").path
            if FileManager.default.fileExists(atPath: f) { return f }
        }
        return nil
    }

    /// A Codex chat's log: ~/.codex/sessions/<year>/<month>/<day>/rollout-<time>-<id>.jsonl
    /// (newest days first, so the search stays short).
    static func codexTranscript(id: String) -> String? {
        let fm = FileManager.default
        let root = fm.homeDirectoryForCurrentUser.appendingPathComponent(".codex/sessions").path
        func sub(_ p: String) -> [String] {
            ((try? fm.contentsOfDirectory(atPath: p)) ?? []).sorted(by: >).map { (p as NSString).appendingPathComponent($0) }
        }
        var days = 0
        for y in sub(root) { for m in sub(y) { for d in sub(m) {
            for f in sub(d) where f.hasSuffix("\(id).jsonl") { return f }
            days += 1
            if days > 60 { return nil }
        } } }
        return nil
    }

    /// The last messages of a Codex chat log (`response_item` lines holding a `message`).
    static func parseCodex(path: String, limit: Int = 120) -> [HistoryMessage] {
        guard let h = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        let chunk: UInt64 = 4_000_000
        let start = size > chunk ? size - chunk : 0
        try? h.seek(toOffset: start)
        guard var data = try? h.readToEnd() else { return [] }
        if start > 0, let nl = data.firstIndex(of: 0x0A) { data = data.subdata(in: data.index(after: nl)..<data.endIndex) }
        let tag = Data("\"response_item\"".utf8)
        var picked: [(fromUser: Bool, text: String)] = []
        for line in data.split(separator: 0x0A) where line.range(of: tag) != nil {
            guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let p = o["payload"] as? [String: Any], p["type"] as? String == "message",
                  let role = p["role"] as? String, role == "user" || role == "assistant",
                  let blocks = p["content"] as? [[String: Any]] else { continue }
            let texts = blocks.compactMap { b -> String? in
                let t = b["type"] as? String
                return t == "input_text" || t == "output_text" ? b["text"] as? String : nil
            }.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
             .filter { !$0.isEmpty && !$0.hasPrefix("<") && !$0.hasPrefix("# AGENTS.md") }
            guard !texts.isEmpty else { continue }
            picked.append((role == "user", texts.joined(separator: "\n\n")))
        }
        return merge(picked.suffix(limit * 2), limit: limit)
    }

    /// Oldest first in, messages out: back-to-back replies become one.
    private static func merge<S: Sequence>(_ picked: S, limit: Int) -> [HistoryMessage] where S.Element == (fromUser: Bool, text: String) {
        var out: [HistoryMessage] = []
        var n = 0
        for p in picked {
            if let last = out.last, !last.fromUser, !p.fromUser {
                out[out.count - 1].text += "\n\n" + p.text
            } else {
                n += 1
                out.append(HistoryMessage(id: n, fromUser: p.fromUser, text: p.text))
            }
        }
        return Array(out.suffix(limit))
    }

    /// The last ~120 messages. Reads only the end of the file (transcripts grow to tens of MB,
    /// mostly tool output) and walks it backwards, decoding only lines that can hold a message,
    /// and stops as soon as it has enough. Skips system wrappers (`<…>`), tool calls/results,
    /// thinking, meta and side-chain entries; merges back-to-back replies from Claude.
    static func parse(path: String, limit: Int = 120) -> [HistoryMessage] {
        if path.contains("/.codex/") { return parseCodex(path: path, limit: limit) }
        guard let h = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        let chunk: UInt64 = 4_000_000
        let start = size > chunk ? size - chunk : 0
        try? h.seek(toOffset: start)
        guard var data = try? h.readToEnd() else { return [] }
        if start > 0, let nl = data.firstIndex(of: 0x0A) { data = data.subdata(in: data.index(after: nl)..<data.endIndex) }

        let userTag = Data("\"type\":\"user\"".utf8), asstTag = Data("\"type\":\"assistant\"".utf8)
        let toolResult = Data("\"tool_result\"".utf8)
        var picked: [(fromUser: Bool, text: String)] = []      // newest first
        var end = data.endIndex
        while end > data.startIndex, picked.count < limit * 2 {
            let lineStart = data[data.startIndex..<end].lastIndex(of: 0x0A).map { data.index(after: $0) } ?? data.startIndex
            let line = data[lineStart..<end]
            end = lineStart > data.startIndex ? data.index(before: lineStart) : data.startIndex
            guard !line.isEmpty else { continue }
            let isUser = line.range(of: userTag) != nil
            guard isUser || line.range(of: asstTag) != nil else { continue }
            if isUser, line.range(of: toolResult) != nil { continue }   // tool output: never shown, often huge
            guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let type = o["type"] as? String, type == "user" || type == "assistant",
                  (o["isMeta"] as? Bool) != true, (o["isSidechain"] as? Bool) != true,
                  let msg = o["message"] as? [String: Any] else { continue }
            var parts: [String] = []
            if let s = msg["content"] as? String { parts = [s] }
            else if let blocks = msg["content"] as? [[String: Any]] {
                parts = blocks.compactMap { b in b["type"] as? String == "text" ? b["text"] as? String : nil }
            }
            let cleaned = parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !$0.hasPrefix("<") && !$0.hasPrefix("[Request interrupted") }
            guard !cleaned.isEmpty else { continue }
            picked.append((type == "user", cleaned.joined(separator: "\n\n")))
        }

        return merge(picked.reversed(), limit: limit)
    }
}

// MARK: - Full view

struct FullChatView: View {
    let model: NotchModel                    // not observed: see ComposerFocus
    @ObservedObject var reveal = FullReveal.shared
    @ObservedObject var store = RunStore.shared
    @ObservedObject var chat = QuickChat.shared
    @ObservedObject var history = TranscriptLoader.shared
    @ObservedObject var search = ChatSearch.shared
    let geo: NotchGeometry
    @State private var hooksInstalled = HookInstaller.isInstalled

    var body: some View {
        VStack(spacing: 0) {
            topBand
            HStack(spacing: 0) {
                sidebar
                    .frame(width: 214)
                Rectangle().fill(Color.white.opacity(0.07)).frame(width: 1)
                    .padding(.vertical, 6)
                conversation
            }
            .padding(.horizontal, 24)      // the ears (14) plus breathing room
        }
        .padding(.bottom, 22)
        .background(DragSurface())
        .overlay(alignment: .top) {
            if search.isOpen {
                ZStack(alignment: .top) {
                    Color.black.opacity(0.55)
                        .contentShape(Rectangle())
                        .onTapGesture { search.close() }
                    ChatSearchView(maxRows: 9)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black))
                        .shadow(color: .black.opacity(0.6), radius: 24, y: 8)
                        .frame(width: 520)
                        .padding(.top, geo.notch.height + 26)
                }
                .transition(.opacity)
            }
        }
        .onAppear { if reveal.ready { startLoading() } }
        .onChange(of: reveal.ready) { _, r in if r { startLoading() } }   // only once it has opened
        .onDisappear { TranscriptLoader.shared.stop() }
        .onChange(of: chat.target?.id) { _, _ in TranscriptLoader.shared.follow(chat.target) }
    }

    private func startLoading() {
        TranscriptLoader.shared.follow(chat.target)
        TranscriptLoader.shared.start()
    }

    /// Grey placeholder bars while the big chat opens.
    private func skeletonBars(_ widths: [CGFloat], height: CGFloat, spacing: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(Array(widths.enumerated()), id: \.offset) { _, w in
                RoundedRectangle(cornerRadius: height / 2, style: .continuous)
                    .fill(Color.white.opacity(0.06))
                    .frame(width: w, height: height)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// Level with the notch: clicking here closes, the menu sits at the right.
    private var topBand: some View {
        HStack(spacing: 0) {
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture { NotchController.shared.collapse() }
                .notchDrag()
            SettingsMenu(hooksInstalled: $hooksInstalled)
                .padding(.trailing, 30)
        }
        .frame(height: geo.notch.height)
    }

    // MARK: sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.spring(duration: 0.25)) { chat.startNewChat() }
                NotchController.shared.focusComposer()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "square.and.pencil").font(.system(size: 11.5, weight: .semibold))
                    Text("New chat").font(.system(size: 12.5, weight: .medium))
                    Spacer()
                    Text("⌘N").font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.3))
                }
                .foregroundStyle(.white.opacity(isNewChat ? 0.95 : 0.65))
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.white.opacity(isNewChat ? 0.1 : 0)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Text("Chats")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.3))
                .padding(.horizontal, 10).padding(.top, 6)

            if !reveal.ready {
                skeletonBars([150, 120, 160, 110, 140], height: 26, spacing: 10).padding(.leading, 10).padding(.top, 4)
            } else {
            GeometryReader { box in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 2) {
                        ForEach(store.recentChats) { r in SidebarRow(run: r) }
                    }
                    // the empty space under the list can be grabbed to move the whole thing
                    .frame(minHeight: box.size.height, alignment: .top)
                    .background(DragSurface())
                }
            }
            .transition(.opacity)
            }
        }
        .padding(.leading, 2).padding(.trailing, 10)
        .padding(.top, 4)
    }

    private var isNewChat: Bool { chat.target == nil }

    // MARK: conversation

    private var conversation: some View {
        VStack(spacing: 10) {
            header
            if !reveal.ready || (chat.target != nil && history.messages.isEmpty && !history.settled && chat.items.isEmpty) {
                skeletonBars([420, 360, 0, 300, 460, 380, 0, 240], height: 12, spacing: 14)
                    .padding(.horizontal, 18).padding(.top, 10)
            } else {
            ScrollViewReader { proxy in
              GeometryReader { box in
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if history.loading && history.messages.isEmpty {
                            HStack(spacing: 7) {
                                SpinnerRing(size: 11)
                                Text("Loading the conversation…").font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.4))
                            }
                        }
                        if chat.target == nil && !chat.hasConversation {
                            emptyState
                        }
                        ForEach(chat.target == nil ? [] : history.messages) { m in
                            MessageBubble(fromUser: m.fromUser, text: m.text)
                        }
                        ForEach(chat.items) { item in
                            switch item.kind {
                            case .user:
                                if !item.images.isEmpty {
                                    HStack { Spacer(minLength: 80); SentImages(images: item.images) }
                                }
                                if !item.text.isEmpty { MessageBubble(fromUser: true, text: item.text) }
                            case .assistant: MessageBubble(fromUser: false, text: item.text)
                            case .note:
                                Text(item.text).font(.system(size: 11)).foregroundStyle(.white.opacity(0.35))
                                    .frame(maxWidth: .infinity, alignment: .center)
                            case .error:
                                Text(item.text).font(.system(size: 12)).foregroundStyle(Color(nsColor: .systemRed).opacity(0.9))
                            }
                        }
                        if let s = chat.status {
                            HStack(spacing: 7) {
                                SpinnerRing(size: 11)
                                Text(s).font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.5))
                            }
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 6)
                    .frame(minHeight: box.size.height, alignment: .top)
                    .background(DragSurface())
                }
              }
                .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { proxy.scrollTo("end", anchor: .bottom) } }
                .onChange(of: history.messages.count) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
                .onChange(of: chat.items) { _, _ in withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("end", anchor: .bottom) } }
                .onChange(of: chat.status) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
            }
            .transition(.opacity)
            }
            Composer(model: model)
                .padding(.leading, 16)
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(chat.target?.headline ?? "New chat")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(chat.target.map { "\($0.project) · \($0.sourceLabel)" } ?? chat.folderName)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.4))
                    .lineLimit(1)
            }
            Spacer()
            if let t = chat.target {
                Button {
                    NotchController.shared.collapse()
                    RunStore.shared.open(t)
                } label: {
                    HStack(spacing: 4) {
                        Text(t.isQuickChat ? "" : "Open in \(t.sourceLabel)")
                        Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .bold))
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Capsule().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
            } else if chat.sessionId != nil && !chat.isRunning {
                Button("Continue in Terminal") { chat.continueInTerminal() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 4)
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "sparkle").font(.system(size: 22, weight: .light)).foregroundStyle(.white.opacity(0.25))
            Text("Ask \(chat.agent.name) anything about \(chat.folderName).")
                .font(.system(size: 12.5)).foregroundStyle(.white.opacity(0.4))
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }
}

struct SidebarRow: View {
    let run: Run
    @ObservedObject var chat = QuickChat.shared
    @State private var hover = false

    private var selected: Bool { chat.target?.id == run.id }

    var body: some View {
        Button {
            withAnimation(.spring(duration: 0.25)) { chat.select(run) }
            RunStore.shared.markSeen(run)
            NotchController.shared.focusComposer()
        } label: {
            HStack(spacing: 9) {
                indicator.frame(width: 14, height: 14)
                VStack(alignment: .leading, spacing: 1) {
                    Text(run.headline).font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.white.opacity(selected ? 1 : 0.85)).lineLimit(1)
                    Text(run.project).font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.38)).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.white.opacity(selected ? 0.12 : (hover ? 0.06 : 0))))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }

    @ViewBuilder private var indicator: some View {
        switch run.state {
        case .running: RunningIndicator(size: 11)
        case .waiting where run.needsYou: Image(systemName: "ellipsis.bubble.fill").font(.system(size: 10)).foregroundStyle(Color.needsYou)
        case .waiting: SpinnerRing(size: 11)
        case .finished where !run.seen: Circle().fill(Color.finishedDot).frame(width: 6, height: 6)
        default: Circle().fill(Color.white.opacity(0.18)).frame(width: 5, height: 5)
        }
    }
}

struct MessageBubble: View {
    let fromUser: Bool
    let text: String

    var body: some View {
        if fromUser {
            HStack {
                Spacer(minLength: 80)
                Text(text)
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.1)))
                    .textSelection(.enabled)
            }
        } else {
            Text(ConversationView.markdown(text))
                .font(.system(size: 13.5))
                .foregroundStyle(.white.opacity(0.92))
                .lineSpacing(3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
