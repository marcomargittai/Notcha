// Notcha — quick chat: talk to Claude Code from the notch without opening a window.
//
// Runs the Claude Code CLI headless (`claude -p --output-format stream-json`) in the
// chosen project folder and streams the answer back. Follow-ups use `--resume`.

import AppKit
import Combine

struct ChatItem: Identifiable, Equatable {
    enum Kind { case user, assistant, error, note }
    let id = UUID()
    var kind: Kind
    var text: String
    var images: [NSImage] = []
}

/// A picture waiting in the composer (a screenshot you dragged out, or a pasted image).
struct Attachment: Identifiable, Equatable {
    let id = UUID()
    let url: URL            // PNG/JPEG on disk, sent to Claude as an image block
    let thumb: NSImage
    let pixelSize: CGSize
    static func == (a: Attachment, b: Attachment) -> Bool { a.id == b.id }
}

final class QuickChat: ObservableObject {
    static let shared = QuickChat()

    @Published private(set) var items: [ChatItem] = []
    @Published private(set) var isRunning = false
    @Published private(set) var status: String?          // "Reading Header.tsx…"
    /// What you're typing. Kept until you send it or delete it yourself: it survives closing the
    /// notch, switching chats and restarting the app.
    @Published var draft = UserDefaults.standard.string(forKey: "draft") ?? "" {
        didSet {
            if draft.isEmpty, !oldValue.isEmpty, !clearingForSend, !composerIsLive() {
                // the text box was being torn down (notch closing): that's not you deleting it
                let keep = oldValue
                DispatchQueue.main.async { [weak self] in if self?.draft.isEmpty == true { self?.draft = keep } }
                return
            }
            UserDefaults.standard.set(draft, forKey: "draft")
        }
    }
    private var clearingForSend = false
    /// Whether the chat box is on screen and in use (set by the notch).
    var composerIsLive: () -> Bool = { true }
    /// Pictures for the next message. They stay when you switch chats.
    @Published private(set) var attachments: [Attachment] = []
    /// A one-line hint above the composer (e.g. screen recording permission).
    @Published var notice: String?
    @Published var folder: String {
        didSet {
            UserDefaults.standard.set(folder, forKey: "quickChatFolder")
            if oldValue != folder && !suppressReset { newChat() }   // a conversation belongs to one folder
        }
    }
    private(set) var sessionId: String?

    /// The chat this conversation continues (nil = a fresh chat in `folder`). Replies go into
    /// that very chat (--resume, no fork), so they show up in the Claude app too: Claude reloads
    /// the chat's history when you open it, and its next answer knows what was said here.
    /// (Tested: a message written from outside appears after reopening the chat, and Claude's
    /// next reply in the app knew its content.) Never while Claude itself is answering in it.
    @Published private(set) var target: Run?

    private var process: Process?
    private var buffer = Data()
    private var stderrTail = ""
    private var gotResult = false
    private static var loginPath: String?

    init() {
        folder = UserDefaults.standard.string(forKey: "quickChatFolder")
            ?? FileManager.default.homeDirectoryForCurrentUser.path
        Self.captureLoginPath()
    }

    var folderName: String {
        let n = (folder as NSString).lastPathComponent
        return folder == FileManager.default.homeDirectoryForCurrentUser.path ? "Home" : n
    }

    var hasConversation: Bool { !items.isEmpty }

    /// Talk to an existing chat: the next message continues from its full context.
    func select(_ run: Run) {
        guard target?.id != run.id else { return }
        stop()
        items = []
        sessionId = nil
        status = nil
        target = run
        if !run.cwd.isEmpty { suppressReset = true; folder = run.cwd; suppressReset = false }
    }

    /// Back to a fresh chat in the current folder.
    func clearTarget() {
        guard target != nil else { return }
        newChat()
    }

    private var suppressReset = false

    /// Set when you deliberately start a new chat (⌘N or the menu); until the panel opens
    /// again, it stays a new chat instead of jumping back to your last chat.
    private(set) var explicitNew = false

    /// Your last message from the notch, shown in the panel as an ordinary chat row: working
    /// while Claude answers, then finished (blue dot) until you look at it. It outlives switching
    /// chats, like any other finished chat.
    @Published private(set) var reply: Run?
    /// A moment of "sent" on the send button.
    @Published private(set) var justSent = false

    func replySeen() {
        guard reply?.state == .finished, reply?.seen == false else { return }
        reply?.seen = true
    }
    /// Set when you pick a chat yourself (⌘K, the menu, Tab): opening the big chat right
    /// after keeps it instead of jumping back to the chat on screen.
    private(set) var explicitPick = false

    /// Keep talking to the current chat when the big chat opens next.
    func keepTarget() { explicitPick = true }

    /// You chose this chat: talk to it.
    func choose(_ run: Run) {
        select(run)
        explicitPick = true
    }

    func startNewChat(in folder: String? = nil) {
        newChat()
        if let f = folder { suppressReset = true; self.folder = f; suppressReset = false }
        explicitNew = true
    }

    /// When the panel opens with nothing going on here, aim at the chat you last messaged.
    /// When the notch opens: aim at the chat you're looking at / last worked in. This also moves
    /// on from an earlier reply here (that used to pin the box to an old chat), but never while a
    /// reply is still coming in, or right after you deliberately started a new chat.
    func applyDefaultTarget(_ latest: Run?) {
        defer { explicitNew = false; explicitPick = false }
        guard !isRunning, !explicitNew, !explicitPick, let r = latest, target?.id != r.id else { return }
        select(r)
    }

    // MARK: CLI discovery

    /// The Claude Code CLI: the copy bundled with the Claude app (newest version),
    /// else a standalone install.
    static func cliURL() -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let base = home.appendingPathComponent("Library/Application Support/Claude/claude-code")
        var candidates: [(version: [Int], url: URL)] = []
        for v in (try? fm.contentsOfDirectory(atPath: base.path)) ?? [] {
            let vdir = base.appendingPathComponent(v)
            for h in (try? fm.contentsOfDirectory(atPath: vdir.path)) ?? [] {
                let exe = vdir.appendingPathComponent(h).appendingPathComponent("claude.app/Contents/MacOS/claude")
                if fm.isExecutableFile(atPath: exe.path) {
                    candidates.append((v.split(separator: ".").compactMap { Int($0) }, exe))
                }
            }
        }
        if let best = candidates.max(by: { $0.version.lexicographicallyPrecedes($1.version) }) { return best.url }
        for p in [".local/bin/claude", ".claude/local/claude"] {
            let u = home.appendingPathComponent(p)
            if fm.isExecutableFile(atPath: u.path) { return u }
        }
        for p in ["/opt/homebrew/bin/claude", "/usr/local/bin/claude"] where fm.isExecutableFile(atPath: p) {
            return URL(fileURLWithPath: p)
        }
        return nil
    }

    /// Your shell's PATH, so hooks and tools (node, git, …) behave like in a terminal.
    private static func captureLoginPath() {
        DispatchQueue.global(qos: .utility).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh")
            p.arguments = ["-lc", "printf %s \"$PATH\""]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            if let s = String(data: data, encoding: .utf8), !s.isEmpty {
                DispatchQueue.main.async { loginPath = s }
            }
        }
    }

    // MARK: actions

    // MARK: attachments

    static let shotsDir: URL = {
        let d = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/menubar/shots")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    /// Adds a picture to the next message. Big ones are scaled to what Claude actually looks at
    /// (about 1600 px on the long side), which also keeps the message small.
    @discardableResult
    func attach(_ image: CGImage) -> Attachment? {
        guard let a = Self.makeAttachment(image) else { return nil }
        pruneShots()
        attachments.append(a)
        notice = nil
        return a
    }

    /// After drawing on a picture: the edited version takes its place in the chat box.
    func replaceAttachment(_ old: Attachment, with image: CGImage) -> Attachment? {
        guard let i = attachments.firstIndex(where: { $0.id == old.id }),
              let a = Self.makeAttachment(image) else { return nil }
        attachments[i] = a
        try? FileManager.default.removeItem(at: old.url)
        return a
    }

    private static func makeAttachment(_ image: CGImage) -> Attachment? {
        let longest = CGFloat(max(image.width, image.height))
        let scale = min(1, 1600 / max(longest, 1))
        let w = Int((CGFloat(image.width) * scale).rounded()), h = Int((CGFloat(image.height) * scale).rounded())
        var img = image
        if scale < 1, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            if let scaled = ctx.makeImage() { img = scaled }
        }
        let rep = NSBitmapImageRep(cgImage: img)
        var data = rep.representation(using: .png, properties: [:])
        var ext = "png"
        if (data?.count ?? 0) > 3_500_000 {
            data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]); ext = "jpg"
        }
        guard let data else { return nil }
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let url = Self.shotsDir.appendingPathComponent("shot-\(stamp)-\(UUID().uuidString.prefix(4)).\(ext)")
        do { try data.write(to: url) } catch { return nil }
        return Attachment(url: url, thumb: Self.thumbnail(img), pixelSize: CGSize(width: w, height: h))
    }

    /// A small copy for the chat box and sent messages (the full picture stays on disk).
    private static func thumbnail(_ img: CGImage) -> NSImage {
        let s = min(1, 280 / CGFloat(max(img.width, img.height, 1)))
        let w = max(1, Int(CGFloat(img.width) * s)), h = max(1, Int(CGFloat(img.height) * s))
        guard s < 1, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return NSImage(cgImage: img, size: NSSize(width: img.width, height: img.height))
        }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        let small = ctx.makeImage() ?? img
        return NSImage(cgImage: small, size: NSSize(width: w, height: h))
    }

    func removeAttachment(_ a: Attachment) {
        attachments.removeAll { $0.id == a.id }
    }

    /// Paste: an image on the clipboard goes into the composer. Returns false if there was none.
    func pasteImage() -> Bool {
        let pb = NSPasteboard.general
        // text wins: a copied file name or snippet should paste as text
        if pb.string(forType: .string) != nil { return false }
        guard let img = NSImage(pasteboard: pb),
              let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return false }
        attach(cg)
        return true
    }

    /// Screenshots older than a day are deleted.
    private func pruneShots() {
        let fm = FileManager.default
        let pending = Set(attachments.map(\.url.lastPathComponent))
        let cutoff = Date().addingTimeInterval(-86_400)
        for f in (try? fm.contentsOfDirectory(at: Self.shotsDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
            if m < cutoff && !pending.contains(f.lastPathComponent) { try? fm.removeItem(at: f) }
        }
    }

    var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    /// Messages you sent while Claude was still answering: they go out, in order, once it's done.
    private var queue: [(text: String, pics: [Attachment])] = []
    @Published private(set) var queuedCount = 0

    /// The Claude app chat this reply goes into (set while it runs and a moment after).
    private(set) var directId: String?
    private var directEndedAt: [String: Date] = [:]

    /// The end of a run started from here: its hook sends SessionEnd, which must not make the
    /// chat itself drop out of the list.
    func isOwnSessionEnd(_ sid: String) -> Bool {
        if isRunning && directId == sid { return true }
        if let t = directEndedAt[sid], Date().timeIntervalSince(t) < 20 { return true }
        return false
    }

    /// Claude is answering in that chat right now (in the app): wait, don't write over it.
    private func busyInClaude() -> Bool {
        guard let id = sessionId ?? target?.id, let r = RunStore.shared.runs[id] else { return false }
        return r.state == .running || r.state == .waiting
    }
    private var waitingSince: Date?

    /// Sends what's waiting once the chat is free (Claude finished there, or our last reply did).
    private func pumpQueue() {
        guard !isRunning, !queue.isEmpty else { waitingSince = nil; return }
        if busyInClaude(), Date().timeIntervalSince(waitingSince ?? Date()) < 600 {
            if waitingSince == nil { waitingSince = Date() }
            status = "Waiting for Claude to finish in that chat…"
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.pumpQueue() }
            return
        }
        waitingSince = nil
        let next = queue.removeFirst()
        queuedCount = queue.count
        start(text: next.text, pics: next.pics)
    }

    func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let pics = attachments
        guard !text.isEmpty || !pics.isEmpty else { return }
        clearingForSend = true
        draft = ""
        clearingForSend = false
        attachments = []
        notice = nil
        flashSent()
        // a push-opened notch closes once the message is on its way and the cursor is outside
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { NotchController.shared.hoverCheck() }
        // still answering here, or Claude is busy in that chat: it goes out right after, in order
        queue.append((text, pics))
        queuedCount = isRunning || busyInClaude() ? queue.count : queue.count - 1
        pumpQueue()
    }

    private func flashSent() {
        justSent = true
        let token = UUID(); sentToken = token
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            if self?.sentToken == token { self?.justSent = false }
        }
    }
    private var sentToken = UUID()

    private func start(text: String, pics: [Attachment]) {
        guard let cli = Self.cliURL() else {
            items.append(ChatItem(kind: .error, text: "Couldn't find Claude Code. Install the Claude app or the Claude Code CLI."))
            return
        }
        if items.isEmpty, let t = target {
            items.append(ChatItem(kind: .note, text: "Continuing “\(t.headline)”: your messages go into that chat in Claude too."))
        }
        items.append(ChatItem(kind: .user, text: text, images: pics.map(\.thumb)))
        var r = target ?? Run(id: "notch-quick-chat")
        if target == nil { r.title = "Quick chat"; r.cwd = folder }
        r.state = .running
        r.failed = false
        r.seen = false
        r.startedAt = Date()
        r.finishedAt = nil
        reply = r
        status = "Thinking…"
        isRunning = true
        gotResult = false
        stderrTail = ""
        buffer = Data()

        // The message goes in on stdin as stream-json, so pictures travel as real image blocks.
        var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                    "--include-partial-messages", "--permission-mode", "auto"]
        if let sid = sessionId {
            args += ["--resume", sid]
        } else if let t = target {
            args += ["--resume", t.id]                       // straight into that chat
        }
        directId = sessionId ?? target?.id

        let p = Process()
        p.executableURL = cli
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: folder, isDirectory: true)
        var env = ProcessInfo.processInfo.environment
        if let path = Self.loginPath { env["PATH"] = path }
        else { env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" }
        for k in env.keys where k.hasPrefix("CLAUDE_CODE_") || k == "CLAUDECODE" { env[k] = nil }
        // The hook records which app a chat belongs to by this. A reply into a Claude app chat
        // stays that chat's (its row just turns working); a new chat from here is ours.
        // (Started by launchd, the crash watchdog, the app doesn't have it set on its own.)
        env["__CFBundleIdentifier"] = directId != nil ? claudeBundleID : ownBundleID
        p.environment = env

        let out = Pipe(), err = Pipe(), inp = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = inp
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty else { return }
            DispatchQueue.main.async { self?.ingest(d) }
        }
        err.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty, let s = String(data: d, encoding: .utf8) else { return }
            DispatchQueue.main.async { guard let self else { return }; self.stderrTail = String((self.stderrTail + s).suffix(600)) }
        }
        p.terminationHandler = { [weak self] proc in
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async { self?.finished(code: proc.terminationStatus, reason: proc.terminationReason) }
        }
        do {
            try p.run()
            process = p
            let h = inp.fileHandleForWriting
            _ = fcntl(h.fileDescriptor, F_SETNOSIGPIPE, 1)     // the CLI may quit before reading it all
            DispatchQueue.global(qos: .userInitiated).async {
                let payload = Self.userMessage(text: text, images: pics)
                try? h.write(contentsOf: payload)
                try? h.close()
            }
        } catch {
            isRunning = false
            status = nil
            attachments = pics
            items.append(ChatItem(kind: .error, text: "Couldn't start Claude Code: \(error.localizedDescription)"))
        }
    }

    /// One stream-json user message: the pictures first, then your text.
    private static func userMessage(text: String, images: [Attachment]) -> Data {
        var content: [[String: Any]] = []
        for a in images {
            guard let d = try? Data(contentsOf: a.url) else { continue }
            content.append(["type": "image",
                            "source": ["type": "base64",
                                       "media_type": a.url.pathExtension == "jpg" ? "image/jpeg" : "image/png",
                                       "data": d.base64EncodedString()]])
        }
        let words = text.isEmpty ? "Here's a screenshot." : text
        content.append(["type": "text", "text": words])
        let msg: [String: Any] = ["type": "user", "message": ["role": "user", "content": content]]
        var data = (try? JSONSerialization.data(withJSONObject: msg)) ?? Data()
        data.append(0x0A)
        return data
    }

    func stop() {
        queue = []; queuedCount = 0                      // stopping also drops what was waiting
        guard let p = process, p.isRunning else { return }
        p.interrupt()      // SIGINT, like pressing Esc
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if p.isRunning { p.terminate() } }
    }

    func newChat() {
        stop()
        items = []
        sessionId = nil
        status = nil
        target = nil
    }

    /// Hands the conversation to a full terminal session (same context, via --resume).
    func continueInTerminal() {
        guard let sid = sessionId, let cli = Self.cliURL() else { return }
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/menubar")
        let url = dir.appendingPathComponent("continue-\(sid.prefix(8)).command")
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let script = "#!/bin/zsh -l\ncd \(q(folder))\nexec \(q(cli.path)) --resume \(q(sid))\n"
        do {
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            NSWorkspace.shared.open(url)
        } catch {
            items.append(ChatItem(kind: .error, text: "Couldn't open Terminal: \(error.localizedDescription)"))
        }
    }

    // MARK: stream parsing

    private func ingest(_ d: Data) {
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard !line.isEmpty,
                  let o = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            handle(o)
        }
    }

    private func handle(_ o: [String: Any]) {
        switch o["type"] as? String {
        case "system":
            if o["subtype"] as? String == "init", let sid = o["session_id"] as? String { sessionId = sid }

        case "stream_event":
            guard let e = o["event"] as? [String: Any] else { return }
            switch e["type"] as? String {
            case "content_block_start":
                let block = e["content_block"] as? [String: Any]
                if block?["type"] as? String == "tool_use" {
                    status = Self.toolLabel(block?["name"] as? String ?? "", input: nil)
                } else if block?["type"] as? String == "text" {
                    if items.last?.kind != .assistant { items.append(ChatItem(kind: .assistant, text: "")) }
                }
            case "content_block_delta":
                if let delta = e["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
                   let t = delta["text"] as? String {
                    if items.last?.kind != .assistant { items.append(ChatItem(kind: .assistant, text: "")) }
                    items[items.count - 1].text += t
                    status = nil
                }
            default: break
            }

        case "assistant":
            // full message (after streaming): use it for a better tool label with the file name
            let content = ((o["message"] as? [String: Any])?["content"] as? [[String: Any]]) ?? []
            if let tool = content.last(where: { $0["type"] as? String == "tool_use" }) {
                status = Self.toolLabel(tool["name"] as? String ?? "", input: tool["input"] as? [String: Any])
            }

        case "user":
            status = "Thinking…"      // a tool finished; Claude is deciding what's next

        case "result":
            gotResult = true
            if o["is_error"] as? Bool == true {
                let msg = (o["result"] as? String) ?? (o["subtype"] as? String) ?? "Something went wrong."
                items.append(ChatItem(kind: .error, text: msg))
            } else if items.last?.kind != .assistant, let r = o["result"] as? String, !r.isEmpty {
                items.append(ChatItem(kind: .assistant, text: r))
            }
            if let sid = o["session_id"] as? String { sessionId = sid }

        default: break
        }
    }

    private func finished(code: Int32, reason: Process.TerminationReason) {
        isRunning = false
        status = nil
        process = nil
        if !gotResult && code != 0 && reason == .exit {
            let msg = stderrTail.split(separator: "\n").last.map(String.init) ?? "Claude Code exited (\(code))."
            items.append(ChatItem(kind: .error, text: msg))
        }
        // drop an empty assistant bubble (e.g. stopped before any text)
        if let last = items.last, last.kind == .assistant, last.text.isEmpty { items.removeLast() }
        reply?.state = .finished
        reply?.finishedAt = Date()
        reply?.failed = items.last?.kind == .error
        // already looking at it in the big chat: nothing new to point out
        if NotchController.shared.currentMode == .full { reply?.seen = true }
        if let d = directId { directEndedAt[d] = Date() }
        // what you sent meanwhile goes out now (after a moment, so this run's Stop is in)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.pumpQueue() }
    }

    static func toolLabel(_ name: String, input: [String: Any]?) -> String {
        let file = (input?["file_path"] as? String).map { ($0 as NSString).lastPathComponent }
        switch name {
        case "Read": return "Reading \(file ?? "a file")…"
        case "Edit", "MultiEdit": return "Editing \(file ?? "a file")…"
        case "Write": return "Writing \(file ?? "a file")…"
        case "Bash": return (input?["description"] as? String).map { "\($0)…" } ?? "Running a command…"
        case "Grep", "Glob": return "Searching the project…"
        case "WebFetch", "WebSearch": return "Looking on the web…"
        case "Task", "Agent": return "Asking a helper…"
        case "TodoWrite": return "Planning…"
        default:
            if name.hasPrefix("mcp__") { return "Using \(name.split(separator: "_").dropFirst(2).first ?? "a tool")…" }
            return name.isEmpty ? "Working…" : "\(name)…"
        }
    }
}
