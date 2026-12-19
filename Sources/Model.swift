// Notcha — model and tracking.
//
// Data comes from hook.sh (installed as Claude Code hooks), which appends one JSON
// line per hook event to ~/.claude/menubar/sessions/<session_id>.jsonl.

import AppKit
import Combine
import ServiceManagement

let ownBundleID = Bundle.main.bundleIdentifier ?? "com.marco.clauderuns"
let claudeBundleID = "com.anthropic.claudefordesktop"

// MARK: - Run

enum RunState: Equatable { case idle, running, waiting, finished }

struct Run: Identifiable, Equatable {
    let id: String
    var cwd = ""
    var title = ""
    var state: RunState = .idle
    var turnOpen = false              // a prompt was sent and its Stop has not arrived yet
    var failed = false
    var startedAt = Date.distantPast
    var finishedAt: Date?
    var lastEventAt = Date.distantPast
    var bundle = ""
    var hostSession = ""
    var transcriptPath = ""
    var pid: Int32 = 0
    var seen = true
    /// Which agent: "claude" (Claude Code), "codex" or "cursor".
    var tool = "claude"
    var waitingSince: Date?           // when it started asking for your OK
    var waitSeen = false              // you've looked at it since: no more amber

    /// Asking for your OK and you haven't looked yet.
    var needsYou: Bool { state == .waiting && !waitSeen }

    var isQuickChat: Bool { bundle == ownBundleID }
    var isClaude: Bool { tool == "claude" }
    var isCodex: Bool { tool == "codex" }
    /// Claude Code and Codex chats can be continued from the notch; Cursor ones are only shown.
    var canReply: Bool { isClaude || isCodex }
    var toolName: String { tool == "codex" ? "Codex" : tool == "cursor" ? "Cursor" : "Claude" }

    var project: String {
        if cwd.isEmpty { return "Claude" }
        if cwd.contains("/scratch-workspaces/") { return "No folder" }
        let name = (cwd as NSString).lastPathComponent
        return name.isEmpty ? "Claude" : name
    }
    /// Big line: the chat's name (falls back to the project if the chat has none yet).
    var headline: String { title.isEmpty ? project : title }
    /// Small line: the project / repo.
    var subline: String {
        if !isClaude { return title.isEmpty ? sourceLabel : "\(project) · \(toolName)" }   // say which agent
        return title.isEmpty ? sourceLabel : project
    }

    var duration: TimeInterval {
        let end = state == .finished ? (finishedAt ?? Date()) : Date()
        return max(0, end.timeIntervalSince(startedAt))
    }

    var sourceLabel: String {
        if isQuickChat { return "Quick chat" }
        if tool == "cursor" { return "Cursor" }
        if tool == "codex" { return bundle == "com.openai.codex" || bundle.isEmpty ? "Codex" : "Codex · " + terminalName }
        return claudeSourceLabel
    }

    private var terminalName: String {
        switch bundle {
        case "com.apple.Terminal": return "Terminal"
        case "com.googlecode.iterm2": return "iTerm"
        case "com.microsoft.VSCode": return "VS Code"
        case "com.todesktop.230313mzl4w4u92": return "Cursor"
        case "dev.warp.Warp-Stable": return "Warp"
        case "com.mitchellh.ghostty": return "Ghostty"
        default: return "Terminal"
        }
    }

    private var claudeSourceLabel: String {
        if !hostSession.isEmpty || bundle == claudeBundleID { return "Claude app" }
        switch bundle {
        case "com.apple.Terminal": return "Terminal"
        case "com.googlecode.iterm2": return "iTerm"
        case "com.microsoft.VSCode": return "VS Code"
        case "com.todesktop.230313mzl4w4u92": return "Cursor"
        case "dev.warp.Warp-Stable": return "Warp"
        case "com.mitchellh.ghostty": return "Ghostty"
        default: return "Terminal"
        }
    }
}

func formatDuration(_ t: TimeInterval) -> String {
    let s = Int(t)
    if s < 60 { return "\(s)s" }
    if s < 3600 { return "\(s / 60)m \(s % 60)s" }
    return "\(s / 3600)h \((s % 3600) / 60)m"
}

func formatAgo(_ d: Date) -> String {
    let s = Int(Date().timeIntervalSince(d))
    if s < 60 { return "now" }
    if s < 3600 { return "\(s / 60)m" }
    return "\(s / 3600)h"
}

// MARK: - Claude desktop app session records

/// Reads the per-chat records the Claude desktop app keeps in
/// ~/Library/Application Support/Claude/claude-code-sessions/<account>/<org>/local_<id>.json.
/// Parsed values are cached by file modification date, so polling stays cheap.
enum ClaudeAppSessions {
    static let root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions", isDirectory: true)

    private struct Entry { var mtime: Date; var title: String?; var focusedAt: Double?
                           var cwd: String?; var activity: Double; var archived: Bool; var cliId: String? }
    private static var cache: [String: Entry] = [:]       // path -> parsed
    private static var files: [URL] = []
    private static var filesListedAt = Date.distantPast

    private static func allFiles() -> [URL] {
        if Date().timeIntervalSince(filesListedAt) < 10 { return files }
        filesListedAt = Date()
        let fm = FileManager.default
        var out: [URL] = []
        for acct in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            for org in (try? fm.contentsOfDirectory(at: acct, includingPropertiesForKeys: nil)) ?? [] {
                for f in (try? fm.contentsOfDirectory(at: org, includingPropertiesForKeys: nil)) ?? []
                where f.pathExtension == "json" && f.lastPathComponent.hasPrefix("local_") {
                    out.append(f)
                }
            }
        }
        files = out
        return out
    }

    private static func entry(_ f: URL) -> Entry? {
        guard let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        else { return nil }
        if let e = cache[f.path], e.mtime == m { return e }
        guard let d = try? Data(contentsOf: f),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        var focused = (o["lastFocusedAt"] as? NSNumber)?.doubleValue
        if let v = focused, v > 1e11 { focused = v / 1000 }   // milliseconds -> seconds
        let t = o["title"] as? String
        var activity = (o["lastActivityAt"] as? NSNumber)?.doubleValue ?? 0
        if activity > 1e11 { activity /= 1000 }
        let cwd = (o["originCwd"] as? String) ?? (o["cwd"] as? String)
        let e = Entry(mtime: m, title: (t?.isEmpty == false) ? t : nil, focusedAt: focused,
                      cwd: cwd, activity: activity, archived: o["isArchived"] as? Bool ?? false,
                      cliId: o["cliSessionId"] as? String)
        cache[f.path] = e
        return e
    }

    private static func file(for hostId: String) -> URL? {
        allFiles().first { $0.deletingPathExtension().lastPathComponent == hostId }
    }

    /// Project folders from your Claude app chats, most recently active first.
    static func recentFolders() -> [(path: String, at: Double)] {
        var best: [String: Double] = [:]
        for f in allFiles() {
            guard let e = entry(f), !e.archived, let c = e.cwd, !c.isEmpty,
                  !c.contains("/scratch-workspaces/"), !c.contains("/.claude/worktrees/") else { continue }
            best[c] = max(best[c] ?? 0, e.activity)
        }
        return best.map { ($0.key, $0.value) }.sorted { $0.at > $1.at }
    }

    /// Every chat in the Claude app (not archived) that Claude Code can resume: for ⌘K search.
    static func allChats() -> [(cliId: String, hostId: String, title: String, cwd: String, at: Double)] {
        allFiles().compactMap { f in
            guard let e = entry(f), !e.archived, let id = e.cliId, !id.isEmpty else { return nil }
            return (id, f.deletingPathExtension().lastPathComponent, e.title ?? "", e.cwd ?? "",
                    max(e.activity, e.focusedAt ?? 0))
        }
    }

    // MARK: "Mark as unread" in the Claude app

    private static let storage = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Claude/Local Storage/leveldb", isDirectory: true)
    private static var unreadCache: (stamp: Date, ids: Set<String>) = (.distantPast, [])
    private static var unreadCheckedAt = Date.distantPast

    /// Chats you marked as unread in the Claude app (their local_… ids). Claude keeps this in its
    /// web storage (a LevelDB folder) under "epitaxy-unread-v1"; the newest copy wins: the live
    /// .log file holds everything written since the last flush, else the highest-numbered table.
    static func markedUnread() -> Set<String> {
        if Date().timeIntervalSince(unreadCheckedAt) < 2 { return unreadCache.ids }
        unreadCheckedAt = Date()
        let fm = FileManager.default
        let files = ((try? fm.contentsOfDirectory(at: storage, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { ["log", "ldb"].contains($0.pathExtension) }
        let stamp = files.compactMap { (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate }.max() ?? .distantPast
        if stamp == unreadCache.stamp { return unreadCache.ids }
        // newest first: the .log, then tables by number, highest first
        let ordered = files.sorted { a, b in
            if (a.pathExtension == "log") != (b.pathExtension == "log") { return a.pathExtension == "log" }
            return a.lastPathComponent > b.lastPathComponent
        }
        var ids: Set<String>?
        for f in ordered {
            guard let d = try? Data(contentsOf: f), let text = String(data: d, encoding: .isoLatin1) else { continue }
            guard let r = text.range(of: "\"explicitUnreadIds\":[", options: .backwards) else { continue }
            guard let end = text[r.upperBound...].firstIndex(of: "]") else { continue }
            let list = text[r.upperBound..<end]
            ids = Set(list.split(separator: ",").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")) }
                        .filter { $0.hasPrefix("local_") })
            break
        }
        unreadCache = (stamp, ids ?? [])
        return unreadCache.ids
    }

    /// One Claude app chat by its local_… id, for showing a chat the notch wasn't tracking.
    static func chat(hostId: String) -> (cliId: String, title: String, cwd: String, at: Double)? {
        guard let f = file(for: hostId), let e = entry(f), let id = e.cliId, !id.isEmpty else { return nil }
        return (id, e.title ?? "", e.cwd ?? "", e.activity)
    }

    static func title(for hostId: String) -> String? {
        guard !hostId.isEmpty, let f = file(for: hostId) else { return nil }
        return entry(f)?.title
    }

    /// When this chat was last focused in the Claude app (seconds since 1970).
    static func lastFocusedAt(_ hostId: String) -> Double? {
        guard !hostId.isEmpty, let f = file(for: hostId) else { return nil }
        return entry(f)?.focusedAt
    }

    /// The chat most recently focused in the Claude app (the one on screen).
    static func focusedSessionId() -> String? {
        var best: (String, Double)?
        for f in allFiles() {
            guard let at = entry(f)?.focusedAt else { continue }
            if best == nil || at > best!.1 { best = (f.deletingPathExtension().lastPathComponent, at) }
        }
        return best?.0
    }

    /// True when the Claude app is in front and showing this exact chat.
    static func isOnScreen(_ hostId: String) -> Bool {
        guard !hostId.isEmpty,
              NSWorkspace.shared.frontmostApplication?.bundleIdentifier == claudeBundleID else { return false }
        return focusedSessionId() == hostId
    }
}

// MARK: - Store

enum AlertKind { case finished, waiting, failed }

final class RunStore: ObservableObject {
    static let shared = RunStore()

    @Published private(set) var runs: [String: Run] = [:]
    @Published var soundEnabled = UserDefaults.standard.object(forKey: "soundEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(soundEnabled, forKey: "soundEnabled") }
    }
    /// How a finished chat shows up: a small banner from the notch (default), or quietly,
    /// with the spinner turning into a white dot.
    @Published var subtleFinish = UserDefaults.standard.bool(forKey: "subtleFinish") {
        didSet { UserDefaults.standard.set(subtleFinish, forKey: "subtleFinish") }
    }
    /// While chats run: the spinning ring with the count (default), or a small pulsing dot.
    @Published var pulseWhileRunning = UserDefaults.standard.object(forKey: "pulseWhileRunning") as? Bool ?? true {   // the dot is the default
        didSet { UserDefaults.standard.set(pulseWhileRunning, forKey: "pulseWhileRunning") }
    }
    /// Hold ⌥ and drag anywhere to copy a screenshot to the clipboard.
    @Published var optionDragShots = UserDefaults.standard.object(forKey: "optionDragShots") as? Bool ?? true {
        didSet { UserDefaults.standard.set(optionDragShots, forKey: "optionDragShots") }
    }
    /// Called when something deserves the user's attention (notch alert).
    var onAlert: ((Run, AlertKind) -> Void)?
    /// Whether the quick-chat panel is open (quick chats count as seen while it is).
    var isPanelOpen: () -> Bool = { false }

    let dir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/menubar/sessions", isDirectory: true)

    private var offsets: [String: UInt64] = [:]
    private var inodes: [String: Int] = [:]
    private var transcriptChecked: [String: Date] = [:]
    private var pendingAlerts: [String: DispatchWorkItem] = [:]
    private var timer: Timer?
    private var primed = false
    private var lastPrune = Date.distantPast
    private var lastLiveness = Date.distantPast
    private var lastOnScreenCheck = Date.distantPast

    var running: [Run] {
        runs.values.filter { $0.state == .running || $0.state == .waiting }
            .sorted { $0.startedAt > $1.startedAt }
    }
    /// Finished chats you haven't looked at yet. Once seen they leave the list.
    var finished: [Run] {
        runs.values.filter { $0.state == .finished && !$0.seen }
            .sorted { ($0.finishedAt ?? .distantPast) > ($1.finishedAt ?? .distantPast) }
    }
    var unseenCount: Int { finished.count }
    var isWaiting: Bool { running.contains { $0.needsYou } }

    /// Recently used project folders, newest first (for the quick-chat folder picker).
    /// The chat you most recently sent a message to (outside the quick chat).
    /// The chat the box replies to by default: among chats you've actually written in (only
    /// those reach us, through the hooks), the one you most recently wrote in *or looked at*.
    /// Just browsing an old chat in Claude never makes it the default; viewing one you've been
    /// working with does.
    var latestRun: Run? {
        runs.values.filter { !$0.isQuickChat && $0.canReply && $0.startedAt > .distantPast }
            .max { Self.lastTouched($0) < Self.lastTouched($1) }
    }

    /// The Claude chat on your screen right now (Claude app in front), if it's one we know.
    var chatOnScreen: Run? {
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == claudeBundleID,
              let h = ClaudeAppSessions.focusedSessionId() else { return nil }
        return runs.values.first { $0.hostSession == h && $0.isClaude && !$0.isQuickChat }
    }

    /// Who the chat box talks to when the notch opens: the chat you're looking at, else the one
    /// you most recently wrote in or looked at.
    var defaultReplyTarget: Run? { chatOnScreen ?? latestRun }

    /// Last time you wrote in this chat, or looked at it in the Claude app (whichever is later).
    static func lastTouched(_ r: Run) -> Double {
        let wrote = r.startedAt.timeIntervalSince1970
        let looked = ClaudeAppSessions.lastFocusedAt(r.hostSession) ?? 0
        return max(wrote, looked)
    }

    /// Chats to continue, most recent first.
    var recentChats: [Run] {
        runs.values.filter { !$0.isQuickChat && $0.canReply && $0.startedAt > .distantPast }
            .sorted { $0.startedAt > $1.startedAt }
    }

    /// Project folders for a new chat: ones used today plus everything the Claude app knows.
    private var foldersCache: (at: Date, list: [String])?

    /// Cached for a few seconds: the panel's "talking to" menu asks for it on every redraw,
    /// and building it touches ~100 session files (that cost frames while the notch opened).
    var allRecentFolders: [String] {
        if let c = foldersCache, Date().timeIntervalSince(c.at) < 8 { return c.list }
        let list = buildAllRecentFolders()
        foldersCache = (Date(), list)
        return list
    }

    private func buildAllRecentFolders() -> [String] {
        var out = recentFolders
        for (p, _) in ClaudeAppSessions.recentFolders() where !out.contains(p) {
            if FileManager.default.fileExists(atPath: p) { out.append(p) }
        }
        return out
    }

    var recentFolders: [String] {
        let sorted = runs.values.sorted { $0.lastEventAt > $1.lastEventAt }
        var seen = Set<String>(), out: [String] = []
        for r in sorted where !r.cwd.isEmpty && !r.cwd.contains("/scratch-workspaces/") && !r.isQuickChat {
            if seen.insert(r.cwd).inserted { out.append(r.cwd) }
        }
        return out
    }

    func start() {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        prune(force: true)
        scan()
        primed = true
        let t = Timer(timeInterval: 0.75, repeats: true) { [weak self] _ in self?.scan() }
        t.tolerance = 0.25
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    // MARK: scanning

    private func scan() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey, .fileResourceIdentifierKey])
        else { return }
        var changed = false
        var live = Set<String>()

        for f in files where f.pathExtension == "jsonl" {
            let sid = f.deletingPathExtension().lastPathComponent
            live.insert(sid)
            let rv = try? f.resourceValues(forKeys: [.fileSizeKey, .fileResourceIdentifierKey])
            let size = UInt64(rv?.fileSize ?? 0)
            let inode = (rv?.fileResourceIdentifier as? NSObject)?.hash ?? 0
            if inodes[sid] != inode || size < (offsets[sid] ?? 0) {    // recreated or truncated
                inodes[sid] = inode
                offsets[sid] = 0
            }
            let from = offsets[sid] ?? 0
            guard size > from, let h = try? FileHandle(forReadingFrom: f) else { continue }
            defer { try? h.close() }
            try? h.seek(toOffset: from)
            let data = h.readDataToEndOfFile()
            guard let lastNL = data.lastIndex(of: 0x0A) else { continue }   // only complete lines
            let chunk = data[data.startIndex...lastNL]
            offsets[sid] = from + UInt64(chunk.count)
            for line in chunk.split(separator: 0x0A) where apply(line: Data(line), sid: sid) {
                changed = true
            }
        }

        for sid in runs.keys where !live.contains(sid) {
            runs[sid] = nil; offsets[sid] = nil; inodes[sid] = nil; changed = true
        }
        if checkLiveness() { changed = true }
        if autoMarkSeen() { changed = true }
        prune(force: false)
        if changed { objectWillChange.send() }
    }

    private func prune(force: Bool) {
        guard force || Date().timeIntervalSince(lastPrune) > 3600 else { return }
        lastPrune = Date()
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for f in files where f.pathExtension == "jsonl" {
            let sid = f.deletingPathExtension().lastPathComponent
            if let r = runs[sid], r.state == .running || r.state == .waiting { continue }
            let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if Date().timeIntervalSince(m) > 24 * 3600 { try? fm.removeItem(at: f) }
        }
        for f in (try? fm.contentsOfDirectory(at: dir.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []
        where f.pathExtension == "command" {
            try? fm.removeItem(at: f)    // old "Continue in Terminal" launchers
        }
    }

    // MARK: stuck-state protection

    /// Catches runs that ended without a Stop: the process died, or the user interrupted (Esc).
    private func checkLiveness() -> Bool {
        guard Date().timeIntervalSince(lastLiveness) > 2 else { return false }
        lastLiveness = Date()
        var changed = false
        for (sid, r) in runs where r.state == .running || r.state == .waiting {
            // 1. the Claude Code process is gone
            if r.pid > 0, kill(r.pid, 0) != 0, errno == ESRCH {
                settleIdle(sid); changed = true; continue
            }
            // 2. interrupted with Esc: the transcript ends with the interrupt marker
            if r.state == .running, Date().timeIntervalSince(r.lastEventAt) > 3, wasInterrupted(r) {
                settleIdle(sid); changed = true; continue
            }
            // 3. last resort: nothing happened for 45 minutes. A working chat sends a hook event
            //    for every tool it uses and keeps writing its transcript; one that's silent this
            //    long has ended without telling us. (Its process can still be alive: the Claude
            //    app keeps one per open chat, so "process alive" alone never meant "working".)
            if r.state == .running {
                var last = r.lastEventAt
                if let m = mtime(r.transcriptPath) { last = max(last, m) }
                if Date().timeIntervalSince(last) > 45 * 60 { settleIdle(sid); changed = true }
            }
        }
        return changed
    }

    private func settleIdle(_ sid: String) {
        runs[sid]?.state = .idle
        runs[sid]?.turnOpen = false
        pendingAlerts[sid]?.cancel()
        pendingAlerts[sid] = nil
    }

    private func mtime(_ path: String) -> Date? {
        guard !path.isEmpty else { return nil }
        return (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    private func wasInterrupted(_ r: Run) -> Bool {
        guard let m = mtime(r.transcriptPath), m > r.lastEventAt else { return false }
        if let checked = transcriptChecked[r.id], checked >= m { return false }
        transcriptChecked[r.id] = m
        guard let h = FileHandle(forReadingAtPath: r.transcriptPath) else { return false }
        defer { try? h.close() }
        let end = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: end > 6000 ? end - 6000 : 0)
        guard let tail = String(data: h.readDataToEndOfFile(), encoding: .utf8) else { return false }
        let lastLine = tail.split(separator: "\n").last.map(String.init) ?? ""
        return lastLine.contains("[Request interrupted by user")
    }

    // MARK: seen

    /// Chats marked unread in the Claude app (local_… ids), as last seen.
    private var markedUnread: Set<String> = []

    /// "Mark as unread" in Claude shows here as unread too (the blue dot), and stays so until you
    /// open the chat in Claude (which clears Claude's mark) or here.
    private func syncMarkedUnread() -> Bool {
        let now = ClaudeAppSessions.markedUnread()
        guard now != markedUnread else { return false }
        let added = now.subtracting(markedUnread), removed = markedUnread.subtracting(now)
        markedUnread = now
        for host in added {
            if let id = runs.values.first(where: { $0.hostSession == host && !$0.isQuickChat })?.id {
                guard runs[id]?.state != .running, runs[id]?.state != .waiting else { continue }
                runs[id]?.state = .finished
                runs[id]?.seen = false
                if runs[id]?.finishedAt == nil { runs[id]?.finishedAt = Date() }
            } else if let c = ClaudeAppSessions.chat(hostId: host) {
                var r = runs[c.cliId] ?? Run(id: c.cliId)
                r.hostSession = host
                r.cwd = c.cwd
                r.title = c.title
                r.bundle = claudeBundleID
                r.state = .finished
                r.seen = false
                r.startedAt = Date(timeIntervalSince1970: c.at)
                r.finishedAt = Date(timeIntervalSince1970: c.at)
                r.lastEventAt = r.finishedAt ?? Date()
                runs[c.cliId] = r
            }
        }
        // the mark went away in Claude (you opened it there): read here too
        for host in removed {
            for r in runs.values where r.hostSession == host && r.state == .finished { runs[r.id]?.seen = true }
        }
        return true
    }

    /// A finished run counts as seen once you open it after it finished.
    private func autoMarkSeen() -> Bool {
        var changed = syncMarkedUnread()
        // finished and not opened yet, or asking for your OK and not looked at yet
        let unseen = runs.values.filter { (($0.state == .finished && !$0.seen) || $0.needsYou) && !markedUnread.contains($0.hostSession) }
        guard !unseen.isEmpty else { return changed }
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        var focusedNow: String?
        if front == claudeBundleID, Date().timeIntervalSince(lastOnScreenCheck) > 1.5 {
            lastOnScreenCheck = Date()
            focusedNow = ClaudeAppSessions.focusedSessionId()
        }
        for r in unseen {
            let done = r.needsYou ? (r.waitingSince ?? r.lastEventAt) : (r.finishedAt ?? r.lastEventAt)
            var seen = false
            if r.isQuickChat {
                seen = isPanelOpen()
            } else if !r.hostSession.isEmpty {
                if let at = ClaudeAppSessions.lastFocusedAt(r.hostSession), at > done.timeIntervalSince1970 + 0.5 {
                    seen = true
                } else if focusedNow == r.hostSession {
                    seen = true
                }
            } else if !r.bundle.isEmpty, front == r.bundle, Date().timeIntervalSince(done) > 1 {
                seen = true
            }
            if seen {
                if r.needsYou { runs[r.id]?.waitSeen = true } else { runs[r.id]?.seen = true }
                changed = true
            }
        }
        return changed
    }

    // MARK: events

    /// returns true if something visible changed
    private func apply(line: Data, sid: String) -> Bool {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let payload = obj["payload"] as? [String: Any] else { return false }
        let event = (obj["event"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (payload["hook_event_name"] as? String) ?? ""
        let hookTs = Date(timeIntervalSince1970: (obj["ts"] as? Double) ?? Date().timeIntervalSince1970)
        // Live events: stamp with the time we read them (more precise than the hook's whole seconds).
        let ts = primed ? Date() : hookTs

        var r = runs[sid] ?? Run(id: sid)
        let before = r
        r.lastEventAt = ts
        if let cwd = payload["cwd"] as? String, !cwd.isEmpty { r.cwd = cwd }
        else if let c = obj["cwd_hint"] as? String, !c.isEmpty { r.cwd = c }     // Cursor: first workspace folder
        if let t = obj["tool"] as? String, !t.isEmpty { r.tool = t }
        if let t = payload["transcript_path"] as? String, !t.isEmpty { r.transcriptPath = t }
        if let b = obj["bundle"] as? String, !b.isEmpty { r.bundle = b }
        if let h = obj["host_session"] as? String, !h.isEmpty { r.hostSession = h }
        if let p = obj["pid"] as? String, let n = Int32(p), n > 0 { r.pid = n }

        switch event {
        case "UserPromptSubmit":
            r.turnOpen = true
            r.state = .running
            r.failed = false
            r.startedAt = ts
            r.finishedAt = nil
            r.seen = true
            cancelAlert(sid)
            if let t = ClaudeAppSessions.title(for: r.hostSession) {
                r.title = t
            } else if r.title.isEmpty, let p = payload["prompt"] as? String {
                r.title = Self.cleanTitle(p)
            }

        case "PreToolUse", "PostToolUse":
            // Activity. Also resumes a run after a permission prompt, and catches work
            // that continues after a Stop (e.g. another Stop hook asked Claude to keep going).
            if r.state != .running {
                if r.state == .finished || r.state == .idle { r.startedAt = ts; r.seen = true }
                r.state = .running
                r.finishedAt = nil
                cancelAlert(sid)
            }
            r.turnOpen = true

        case "PermissionRequest":                      // Codex asking for your OK
            if r.state != .waiting { r.waitingSince = ts; r.waitSeen = isLookingAt(r) }
            r.state = .waiting
            r.turnOpen = true
            if primed && !isLookingAt(r) { onAlert?(r, .waiting) }

        case "Notification":
            let type = payload["notification_type"] as? String ?? ""
            let msg = (payload["message"] as? String ?? "").lowercased()
            let isPermission = type.contains("permission") ||
                (type.isEmpty && (msg.contains("permission") || msg.contains("approval")))
            if isPermission, r.turnOpen || r.state == .running {
                if r.state != .waiting { r.waitingSince = ts; r.waitSeen = isLookingAt(r) }
                r.state = .waiting
                if primed && !isLookingAt(r) { onAlert?(r, .waiting) }
            }

        case "Stop", "StopFailure":
            guard r.turnOpen || r.state == .running || r.state == .waiting else { break }
            r.turnOpen = false
            r.state = .finished
            r.failed = event == "StopFailure"
            r.finishedAt = ts
            if let t = ClaudeAppSessions.title(for: r.hostSession) { r.title = t }
            if primed {
                let looking = isLookingAt(r)
                r.seen = looking
                if !looking { scheduleAlert(sid, kind: r.failed ? .failed : .finished) }
            } else {
                // replay at launch: keep it unread unless you opened it since
                if let at = ClaudeAppSessions.lastFocusedAt(r.hostSession) {
                    r.seen = at > ts.timeIntervalSince1970
                } else {
                    r.seen = true
                }
            }

        case "SessionEnd":
            // a reply sent from the notch into this chat ended, not the chat itself
            if QuickChat.shared.isOwnSessionEnd(sid) { return false }
            runs[sid] = nil
            offsets[sid] = nil
            inodes[sid] = nil
            cancelAlert(sid)
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(sid).jsonl"))
            return true

        default: break
        }
        runs[sid] = r
        return before.state != r.state || before.seen != r.seen || before.title != r.title
    }

    /// You're already looking at this chat: no alert, no sound.
    func isLookingAt(_ r: Run) -> Bool {
        if r.isQuickChat { return isPanelOpen() }
        if !r.hostSession.isEmpty { return ClaudeAppSessions.isOnScreen(r.hostSession) }
        return !r.bundle.isEmpty && NSWorkspace.shared.frontmostApplication?.bundleIdentifier == r.bundle
    }

    /// Alerts wait a moment so a Stop that is immediately followed by more work
    /// (another Stop hook made Claude continue) doesn't announce a false finish.
    private func scheduleAlert(_ sid: String, kind: AlertKind) {
        cancelAlert(sid)
        let w = DispatchWorkItem { [weak self] in
            guard let self, let r = self.runs[sid], r.state == .finished, !r.seen else { return }
            self.pendingAlerts[sid] = nil
            self.onAlert?(r, kind)
            if self.soundEnabled { Self.playChime() }
        }
        pendingAlerts[sid] = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: w)
    }

    private func cancelAlert(_ sid: String) {
        pendingAlerts[sid]?.cancel()
        pendingAlerts[sid] = nil
    }

    static func cleanTitle(_ p: String) -> String {
        let firstLine = p.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("<") } ?? ""
        return firstLine.count > 90 ? String(firstLine.prefix(90)) + "…" : firstLine
    }

    static func playChime() {
        guard let s = NSSound(named: "Glass") else { return }
        s.volume = 0.35
        s.play()
    }

    // MARK: actions

    var onOpenQuickChat: (() -> Void)?

    func open(_ r: Run) {
        markSeen(r)
        if r.isQuickChat { onOpenQuickChat?(); return }
        if r.tool == "cursor", let cursor = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.todesktop.230313mzl4w4u92") {
            // open that project's window in Cursor (brings it to the front if it's already open)
            if !r.cwd.isEmpty {
                NSWorkspace.shared.open([URL(fileURLWithPath: r.cwd, isDirectory: true)], withApplicationAt: cursor, configuration: NSWorkspace.OpenConfiguration())
            } else {
                NSWorkspace.shared.openApplication(at: cursor, configuration: .init())
            }
            return
        }
        if !r.hostSession.isEmpty, var c = URLComponents(string: "claude://code/continue") {
            c.queryItems = [URLQueryItem(name: "session", value: r.hostSession)]
            if let url = c.url { NSWorkspace.shared.open(url); return }
        }
        let bundle = r.bundle.isEmpty ? claudeBundleID : r.bundle
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first {
            app.activate()
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) {
            NSWorkspace.shared.openApplication(at: url, configuration: .init())
        }
    }

    func markSeen(_ r: Run) {
        if runs[r.id]?.needsYou == true { runs[r.id]?.waitSeen = true }
        guard runs[r.id]?.seen == false else { return }
        runs[r.id]?.seen = true
    }

    func clearFinished() {
        for r in finished { runs[r.id]?.seen = true }
    }
}

// MARK: - Hook installation

/// Installs hook.sh and registers it in ~/.claude/settings.json (with a backup).
enum HookInstaller {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let hookURL = home.appendingPathComponent(".claude/menubar/hook.sh")
    static let settingsURL = home.appendingPathComponent(".claude/settings.json")

    /// event -> run in background (async) or not
    static let events: [(String, Bool)] = [
        ("UserPromptSubmit", true), ("PreToolUse", true), ("PostToolUse", true),
        ("Notification", true), ("Stop", true), ("StopFailure", true), ("SessionEnd", false),
    ]

    static func command(_ event: String) -> String { "~/.claude/menubar/hook.sh \(event)" }

    static var isInstalled: Bool {
        guard FileManager.default.isExecutableFile(atPath: hookURL.path),
              let d = try? Data(contentsOf: settingsURL),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let hooks = o["hooks"] as? [String: Any] else { return false }
        return events.allSatisfy { ev, _ in
            ((hooks[ev] as? [[String: Any]]) ?? []).contains { group in
                ((group["hooks"] as? [[String: Any]]) ?? []).contains { ($0["command"] as? String) == command(ev) }
            }
        }
    }

    static func install() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: hookURL.deletingLastPathComponent().appendingPathComponent("sessions"),
                               withIntermediateDirectories: true)
        if let bundled = Bundle.main.url(forResource: "hook", withExtension: "sh") {
            try? fm.removeItem(at: hookURL)
            try fm.copyItem(at: bundled, to: hookURL)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hookURL.path)
        }

        var root: [String: Any] = [:]
        if let d = try? Data(contentsOf: settingsURL) {
            guard let o = try JSONSerialization.jsonObject(with: d) as? [String: Any] else {
                throw NSError(domain: "ClaudeRuns", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "settings.json is not a JSON object"])
            }
            root = o
            try? d.write(to: settingsURL.appendingPathExtension("claude-runs-backup"))
        }
        var hooks = root["hooks"] as? [String: Any] ?? [:]
        for (ev, async) in events {
            var groups = (hooks[ev] as? [[String: Any]]) ?? []
            // drop our older entries for this event (any version), keep everyone else's
            groups = groups.compactMap { g in
                var g = g
                let kept = ((g["hooks"] as? [[String: Any]]) ?? []).filter {
                    !(($0["command"] as? String) ?? "").contains(".claude/menubar/hook.sh")
                }
                if kept.isEmpty { return nil }
                g["hooks"] = kept
                return g
            }
            var h: [String: Any] = ["type": "command", "command": command(ev), "timeout": 5]
            if async { h["async"] = true }
            groups.append(["hooks": [h]])
            hooks[ev] = groups
        }
        root["hooks"] = hooks
        let out = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .withoutEscapingSlashes])
        try out.write(to: settingsURL, options: .atomic)
        installOthers()
    }

    // MARK: Codex and Cursor

    static let codexHooksURL = home.appendingPathComponent(".codex/hooks.json")
    static let cursorHooksURL = home.appendingPathComponent(".cursor/hooks.json")
    /// Codex uses Claude Code's event names (plus PermissionRequest for "needs you").
    static let codexEvents = ["UserPromptSubmit", "PreToolUse", "PermissionRequest", "PostToolUse", "Stop"]
    /// Cursor's own names; hook.sh translates them. (Cursor has no "needs your OK" event.)
    static let cursorEvents = ["beforeSubmitPrompt", "preToolUse", "postToolUse", "stop", "sessionEnd"]

    private static func ours(_ cmd: Any?) -> Bool { ((cmd as? String) ?? "").contains(".claude/menubar/hook.sh") }

    /// Adds our hook to Codex and Cursor, if they're installed. Keeps everyone else's hooks,
    /// writes a backup next to each file once, and never throws: a problem here must not
    /// break the Claude Code setup.
    static func installOthers() {
        let fm = FileManager.default
        let script = hookURL.path                         // absolute: no "~" expansion assumed
        if fm.fileExists(atPath: codexHooksURL.deletingLastPathComponent().path) {
            var root = readJSON(codexHooksURL)
            var hooks = root["hooks"] as? [String: Any] ?? [:]
            for ev in codexEvents {
                var groups = ((hooks[ev] as? [[String: Any]]) ?? []).compactMap { g -> [String: Any]? in
                    var g = g
                    let kept = ((g["hooks"] as? [[String: Any]]) ?? []).filter { !ours($0["command"]) }
                    if kept.isEmpty { return nil }
                    g["hooks"] = kept
                    return g
                }
                groups.append(["hooks": [["type": "command", "command": "\(script) \(ev) codex", "timeout": 5]]])
                hooks[ev] = groups
            }
            root["hooks"] = hooks
            writeJSON(root, to: codexHooksURL)
        }
        if fm.fileExists(atPath: cursorHooksURL.deletingLastPathComponent().path) {
            var root = readJSON(cursorHooksURL)
            if root["version"] == nil { root["version"] = 1 }
            var hooks = root["hooks"] as? [String: Any] ?? [:]
            for ev in cursorEvents {
                var list = ((hooks[ev] as? [[String: Any]]) ?? []).filter { !ours($0["command"]) }
                list.append(["command": "\(script) \(ev) cursor"])
                hooks[ev] = list
            }
            root["hooks"] = hooks
            writeJSON(root, to: cursorHooksURL)
        }
    }

    /// Whether Codex / Cursor are set up (for the menu).
    static func installedIn(_ url: URL) -> Bool {
        guard let d = try? Data(contentsOf: url), let s = String(data: d, encoding: .utf8) else { return false }
        return s.contains(".claude/menubar/hook.sh")
    }

    private static func readJSON(_ url: URL) -> [String: Any] {
        guard let d = try? Data(contentsOf: url) else { return [:] }
        let backup = url.appendingPathExtension("ai-notch-backup")
        if !FileManager.default.fileExists(atPath: backup.path) { try? d.write(to: backup) }
        return (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
    }

    private static func writeJSON(_ o: [String: Any], to url: URL) {
        guard let out = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys]) else { return }
        try? out.write(to: url, options: .atomic)
    }
}

// MARK: - Login item

enum LoginItem {
    static var isOn: Bool { SMAppService.mainApp.status == .enabled }
    static func set(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {}
        if SMAppService.mainApp.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
    }
}
