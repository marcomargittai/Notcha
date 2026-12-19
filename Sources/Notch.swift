// Notcha — the notch: one black shape that morphs between
//   hidden   → tucked inside the notch
//   compact  → a small wing on the right: ring with the running count, red dot for finished
//   alert    → grows down briefly: "✓ <chat> finished"
//   expanded → grows into the panel: your chats + an "Ask Claude…" box
//
// All sizes come from the screen's real notch (or a virtual one on Macs without a notch),
// so every MacBook shape uses the same code path.

import SwiftUI
import AppKit
import Combine
import Carbon

// MARK: - Geometry

struct NotchGeometry: Equatable {
    var screen: NSRect        // full screen frame (global)
    var notch: NSRect         // the notch (global, flush with the top); width 0 when there is none
    var hasNotch: Bool
    var fullScreen = false    // a full-screen app: the strip around the notch is solid black

    /// Test switch: `defaults write com.marco.clauderuns simulateNotch none|small|large`
    /// or launch with `--simulate-notch=none|small|large`.
    static var simulated: String? {
        if let a = CommandLine.arguments.first(where: { $0.hasPrefix("--simulate-notch=") }) {
            return String(a.dropFirst("--simulate-notch=".count))
        }
        return UserDefaults.standard.string(forKey: "simulateNotch")
    }

    static func current() -> NotchGeometry? {
        let sim = simulated
        if sim == nil || sim == "real",
           let s = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 && $0.auxiliaryTopLeftArea != nil }),
           let l = s.auxiliaryTopLeftArea, let r = s.auxiliaryTopRightArea {
            let f = s.frame
            // widths don't depend on the coordinate system the areas are reported in
            let left = f.minX + l.width, right = f.maxX - r.width
            let h = s.safeAreaInsets.top
            return NotchGeometry(screen: f, notch: NSRect(x: left, y: f.maxY - h, width: right - left, height: h),
                                 hasNotch: true, fullScreen: FullScreenSpaces.isFullScreen(s))
        }
        guard let s = NSScreen.main ?? NSScreen.screens.first else { return nil }
        let f = s.frame
        switch sim {
        case "small":
            return NotchGeometry(screen: f, notch: NSRect(x: f.midX - 80, y: f.maxY - 32, width: 160, height: 32), hasNotch: true)
        case "large":
            return NotchGeometry(screen: f, notch: NSRect(x: f.midX - 120, y: f.maxY - 38, width: 240, height: 38), hasNotch: true)
        default:
            // no notch: a virtual one in the middle of the menu bar
            let h = max(NSStatusBar.system.thickness, f.maxY - s.visibleFrame.maxY, 24)
            return NotchGeometry(screen: f, notch: NSRect(x: f.midX, y: f.maxY - h, width: 0, height: h), hasNotch: false)
        }
    }
}

// MARK: - Shape

/// Flush with the top edge, rounded at the bottom, with small inverted "ears" that blend
/// it into what's above. `earY` moves the ears down: in a full-screen app the black strip
/// around the notch is part of the background, so the panel should flow out of that strip
/// (ears at its bottom edge) rather than out of the screen edge.
struct NotchShape: Shape {
    var bottomRadius: CGFloat
    var earRadius: CGFloat
    var earY: CGFloat = 0
    /// Liquid droplet hanging from the bottom edge (magnetic hover).
    var dropX: CGFloat = 0          // centre, in the shape's own coordinates
    var dropDepth: CGFloat = 0      // how far it hangs below the body
    var dropWidth: CGFloat = 180

    /// Closed notch (hidden / compact): draw the whole bottom edge as one smooth liquid
    /// curve, so the drop can also spill out beside the notch, glued to it.
    var liquid = false

    /// Extra height the view reserves below the body for the droplet.
    static let dropRoom: CGFloat = 22
    /// How far beside the body the drop can reach.
    static let sideReach: CGFloat = 130

    var animatableData: AnimatablePair<AnimatablePair<AnimatablePair<CGFloat, CGFloat>, CGFloat>,
                                       AnimatablePair<AnimatablePair<CGFloat, CGFloat>, CGFloat>> {
        get { AnimatablePair(AnimatablePair(AnimatablePair(bottomRadius, earRadius), earY),
                             AnimatablePair(AnimatablePair(dropX, dropDepth), dropWidth)) }
        set {
            bottomRadius = newValue.first.first.first; earRadius = newValue.first.first.second
            earY = newValue.first.second
            dropX = newValue.second.first.first; dropDepth = newValue.second.first.second
            dropWidth = newValue.second.second
        }
    }

    func path(in full: CGRect) -> Path {
        // the body is the rect minus the room reserved for the droplet
        let r = CGRect(x: full.minX, y: full.minY, width: full.width, height: max(0, full.height - Self.dropRoom))
        if liquid && dropDepth > 0.3 && r.width > 20 { return liquidPath(r) }
        let y0 = r.minY + max(0, min(earY, r.height / 2))
        let e = max(0, min(earRadius, r.width / 4, (r.maxY - y0) / 2))
        let b = max(0, min(bottomRadius, r.maxY - y0 - e, (r.width - 2 * e) / 2))
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX, y: y0))
        p.addQuadCurve(to: CGPoint(x: r.minX + e, y: y0 + e), control: CGPoint(x: r.minX + e, y: y0))
        p.addLine(to: CGPoint(x: r.minX + e, y: r.maxY - b))
        p.addQuadCurve(to: CGPoint(x: r.minX + e + b, y: r.maxY), control: CGPoint(x: r.minX + e, y: r.maxY))

        // droplet: a wide, shallow belly with a soft, flat-ish bottom and long smooth shoulders
        // (a plateau eased out with smootherstep, so there is no point and no kink anywhere).
        // It can sit anywhere along the bottom edge and blends out before the corners.
        let flatL = r.minX + e + b, flatR = r.maxX - e - b
        let depth = min(dropDepth, Self.dropRoom - 1)
        if depth > 0.3, flatR - flatL > 8 {
            let span = flatR - flatL
            let half = max(16, min(dropWidth / 2, span * 0.5))
            let plateau: CGFloat = 0.3                       // share of the half-width that stays flat
            // near an end the belly gets shallower rather than squeezed into the corner
            let cx = min(max(dropX, flatL + half * 0.35), flatR - half * 0.35)
            var fit = min(1, min(cx - flatL, flatR - cx) / (half * 0.9))
            fit = fit * fit * (3 - 2 * fit)
            let d = depth * (0.45 + 0.55 * fit)
            let fade = max(12, min(half * 0.55, span / 3))
            let n = max(24, Int(span / 3))
            for i in 0...n {
                let x = flatL + span * CGFloat(i) / CGFloat(n)
                let u = abs(x - cx) / half
                var g: CGFloat = 1
                if u >= 1 { g = 0 } else if u > plateau {
                    let s = (u - plateau) / (1 - plateau)
                    g = 1 - s * s * s * (s * (s * 6 - 15) + 10)   // smootherstep
                }
                var edge = min(1, (x - flatL) / fade, (flatR - x) / fade)
                edge = edge * edge * edge * (edge * (edge * 6 - 15) + 10)
                p.addLine(to: CGPoint(x: x, y: r.maxY + d * g * edge))
            }
        }

        p.addLine(to: CGPoint(x: flatR, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.maxX - e, y: r.maxY - b), control: CGPoint(x: r.maxX - e, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - e, y: y0 + e))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: y0), control: CGPoint(x: r.maxX - e, y: y0))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        p.closeSubpath()
        return p
    }

    /// The closed notch with the drop, as one height profile hanging from the top edge:
    /// the body's sides are soft S-curves, the drop is a broad plateau that can sit under
    /// the notch or beside it, and the two are joined with a smooth union (a rounded fillet),
    /// so there is no corner anywhere — it reads as one piece of liquid.
    private func liquidPath(_ r: CGRect) -> Path {
        let L = r.minX, R = r.maxX, H = r.height
        let soft = max(10, min(earRadius + bottomRadius + 6, r.width / 3))   // width of each side's S-curve
        func smoother(_ u: CGFloat) -> CGFloat {
            let s = min(1, max(0, u)); return s * s * s * (s * (s * 6 - 15) + 10)
        }
        func body(_ x: CGFloat) -> CGFloat { H * min(smoother((x - L) / soft), smoother((R - x) / soft)) }

        let depth = min(dropDepth, Self.dropRoom - 1)
        let reach = Self.sideReach
        let cx = min(max(dropX, L - reach), R + reach)
        let outside = max(0, L - cx, cx - R)
        let out = min(1, outside / reach)
        // under the notch it hangs below the body; beside it, it is a smaller blob from the top edge
        let amp = (H + depth) * (1 - 0.65 * out)
        let half = max(24, dropWidth / 2 * (1 - 0.25 * out))
        let plateau: CGFloat = 0.3
        func drop(_ x: CGFloat) -> CGFloat {
            let u = abs(x - cx) / half
            if u >= 1 { return 0 }
            if u <= plateau { return amp }
            return amp * (1 - smoother((u - plateau) / (1 - plateau)))
        }
        // smooth maximum: where body and drop meet, the joint is rounded over about k points
        let k: CGFloat = 14
        func profile(_ x: CGFloat) -> CGFloat {
            let a = body(x), b = drop(x)
            let h = max(k - abs(a - b), 0) / k
            return max(a, b) + h * h * k / 4 * min(1, max(a, b) / k)   // no lip where both are ~0
        }

        let x0 = min(L, cx - half) - 1, x1 = max(R, cx + half) + 1
        var p = Path()
        p.move(to: CGPoint(x: x0, y: r.minY))
        var x = x0
        while x < x1 {
            p.addLine(to: CGPoint(x: x, y: r.minY + profile(x)))
            x += 1.5
        }
        p.addLine(to: CGPoint(x: x1, y: r.minY + profile(x1)))
        p.addLine(to: CGPoint(x: x1, y: r.minY))
        p.closeSubpath()
        return p
    }
}

// MARK: - Model

struct AlertInfo: Equatable {
    var run: Run
    var kind: AlertKind
    static func == (a: AlertInfo, b: AlertInfo) -> Bool { a.run.id == b.run.id && a.kind == b.kind }
}

enum NotchMode: Equatable { case hidden, compact, alert(AlertInfo), expanded, full }

final class NotchModel: ObservableObject {
    @Published var mode: NotchMode = .hidden
    @Published var canvas: CGSize = .zero          // window size
    @Published var shape: CGRect = .zero           // animated shape, window coords (top-left origin)
    @Published var content: CGRect = .zero         // where the content for the current mode lays out
    @Published var bottomRadius: CGFloat = 8
    @Published var earRadius: CGFloat = 0
    @Published var earY: CGFloat = 0
    @Published var dropX: CGFloat = 0
    @Published var dropDepth: CGFloat = 0
    @Published var dropWidth: CGFloat = 180
    @Published var hotZone: CGRect = .zero         // invisible click/drag area over and around the notch
    @Published var stretch: CGFloat = 0            // live drag: <0 pulled up, >0 pulled down
    @Published var dragX: CGFloat = 0              // live drag sideways
    @Published var geo: NotchGeometry?
    @Published var panelHeight: CGFloat = 120      // measured height of the expanded panel
    /// Bump to focus the composer. Lives in its own small object: the chat views only need
    /// this, and watching the whole model made them rebuild on every animation/drag step.
    var focusToken: Int {
        get { ComposerFocus.shared.token }
        set { ComposerFocus.shared.token = newValue }
    }
    @Published var contentShown = false
    /// The size the shape is heading to when you drag it up (the panel from the big chat,
    /// the notch from the panel): it narrows toward it as you pull.
    @Published var dragTarget: CGSize = .zero
    /// Where the panel lives (window coordinates). The panel is built once and kept alive,
    /// hidden, while the notch is closed: building it and focusing its text box on every open
    /// cost ~100 ms mid-animation (measured), which was the stutter.
    @Published var panelFrame: CGRect = .zero

    /// Width while dragged: pulling up narrows it toward `dragTarget`, pulling down or sideways
    /// widens it a touch, like a drop of water getting heavier.
    var stretchedWidth: CGFloat {
        var w = shape.width
        if stretch < 0, dragTarget.width > 0, dragTarget.width < shape.width {
            let span = max(1, shape.height - dragTarget.height)
            let p = min(1, -stretch / span)
            w += (dragTarget.width - shape.width) * p
        }
        return w + max(0, stretch) * 0.35 + abs(dragX) * 0.12
    }
}

/// Whether the big chat shows its real content yet (false = skeleton while it opens).
final class FullReveal: ObservableObject {
    static let shared = FullReveal()
    @Published var ready = true
}

final class ComposerFocus: ObservableObject {
    static let shared = ComposerFocus()
    @Published var token = 0
}

/// Lets the chat box glide between the panel and the big chat.
private struct ComposerSpaceKey: EnvironmentKey { static let defaultValue: Namespace.ID? = nil }
extension EnvironmentValues {
    var composerSpace: Namespace.ID? {
        get { self[ComposerSpaceKey.self] }
        set { self[ComposerSpaceKey.self] = newValue }
    }
}

// MARK: - Window

/// Clicks work on the very first try, even while another app is in front
/// (by default the first click on an inactive window is swallowed).
final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // Our own cursors (the magnifier over a thumbnail) are applied after SwiftUI's, every move,
    // so SwiftUI resetting to the arrow can't make them flicker.
    override func mouseMoved(with e: NSEvent) {
        super.mouseMoved(with: e)
        applyCursor(e)
    }
    override func cursorUpdate(with e: NSEvent) {
        super.cursorUpdate(with: e)
        applyCursor(e)
    }
    /// Whether we put a custom cursor up: then leaving its area must put the arrow back
    /// ourselves (SwiftUI only resets cursors it set).
    private var showingCustomCursor = false

    private func applyCursor(_ e: NSEvent) {
        guard NotchController.shared.isExpanded else { return }     // the hidden panel's thumbnails don't count
        let p = convert(e.locationInWindow, from: nil)
        let topLeft = isFlipped ? p : NSPoint(x: p.x, y: bounds.height - p.y)
        if let c = ThumbCursor.cursor(at: topLeft) {
            c.set()
            showingCustomCursor = c != NSCursor.arrow
        } else if showingCustomCursor {
            NSCursor.arrow.set()
            showingCustomCursor = false
            window?.invalidateCursorRects(for: self)   // let AppKit re-apply e.g. the text field's I-beam
        }
    }

    override func mouseExited(with e: NSEvent) {
        super.mouseExited(with: e)
        if showingCustomCursor { NSCursor.arrow.set(); showingCustomCursor = false }
    }

    // Safety net under SwiftUI: right after the notch swaps its content (every open and close),
    // SwiftUI can swallow a click without acting on it, and it eats the mouse-up too. So each
    // click is noted on mouse-down; once the button is released, if nothing opened, closed or
    // jumped, the controller decides from the click position itself.
    override func mouseDown(with e: NSEvent) {
        let down = e.locationInWindow
        let screenDown = NSEvent.mouseLocation
        let before = NotchController.shared.actions
        NotchController.shared.engaged()
        dlog("click reached the notch window")
        super.mouseDown(with: e)
        let point = convert(down, from: nil)
        let topLeft = isFlipped ? point : NSPoint(x: point.x, y: bounds.height - point.y)
        Self.whenReleased(started: CACurrentMediaTime()) {
            let now = NSEvent.mouseLocation
            guard hypot(now.x - screenDown.x, now.y - screenDown.y) < 6 else { return }   // a drag
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                guard NotchController.shared.actions == before else { dlog("…handled by SwiftUI"); return }
                NotchController.shared.missedClick(at: topLeft)
            }
        }
    }

    /// Calls `done` once the mouse button is up (checked every 30 ms, gives up after 1.5 s).
    private static func whenReleased(started: CFTimeInterval, _ done: @escaping () -> Void) {
        if NSEvent.pressedMouseButtons & 1 == 0 { done(); return }
        guard CACurrentMediaTime() - started < 1.5 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { whenReleased(started: started, done) }
    }
}

final class NotchPanel: NSPanel {
    /// The text fields' editor (SwiftUI's own; replacing it crashes SwiftUI) with macOS's
    /// word completion and inline predictions turned off. F5, the key that pops up the
    /// completion list, is swallowed by the notch's key monitor.
    override func fieldEditor(_ createFlag: Bool, for object: Any?) -> NSText? {
        let editor = super.fieldEditor(createFlag, for: object)
        if let tv = editor as? NSTextView {
            tv.isAutomaticTextCompletionEnabled = false
            if #available(macOS 14.0, *) { tv.inlinePredictionType = .no }
        }
        return editor
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    /// macOS would push the window below the menu bar; it belongs on top of it.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

// MARK: - Controller

final class NotchController {
    static let shared = NotchController()

    let model = NotchModel()
    private let store = RunStore.shared
    private let chat = QuickChat.shared
    private var panel: NotchPanel?
    private var canvasRect: NSRect = .zero          // window frame (global)
    private var shapeGlobal: NSRect = .zero         // current shape target (global)
    private var generation = 0
    private var bag = Set<AnyCancellable>()
    private var monitors: [Any] = []
    private var observers: [NSObjectProtocol] = []
    private var alertQueue: [AlertInfo] = []
    private var alertWork: DispatchWorkItem?
    private var hoveringAlert = false

    var isExpanded: Bool { state == .expanded || state == .full }
    var currentMode: NotchMode { state }
    /// Bumped by every click-driven action, so the window can tell whether SwiftUI handled a click.
    private(set) var actions = 0

    /// A click SwiftUI didn't act on (`p` in window coordinates, top-left origin).
    func missedClick(at p: CGPoint) {
        switch state {
        case .hidden, .compact:
            if model.hotZone.contains(p) || model.shape.insetBy(dx: -2, dy: -2).contains(p) {
                dlog("missed click → open")
                expand()
            }
        case .expanded, .full:
            // the strip level with the notch closes it
            // (minus the right end, where the … menu sits)
            let band = CGRect(x: model.shape.minX, y: model.shape.minY, width: max(0, model.shape.width - 70),
                              height: model.geo?.notch.height ?? 32)
            if band.contains(p) { dlog("missed click → close"); collapse() }
        case .alert: break
        }
    }

    // sizes
    private let panelWidth: CGFloat = 480
    private let alertWidth: CGFloat = 300
    private let alertBody: CGFloat = 32
    /// Motion vocabulary. Growing is quick with a hint of overshoot (it feels alive),
    /// shrinking is decisive with no bounce, content comes into focus a beat after the shape.
    private enum Motion {
        static let grow = Animation.spring(response: 0.38, dampingFraction: 0.84)
        static let shrink = Animation.spring(response: 0.3, dampingFraction: 0.96)
        static let resize = Animation.spring(response: 0.3, dampingFraction: 0.9)
        static let breathe = Animation.spring(response: 0.3, dampingFraction: 0.7)
        static let contentIn = Animation.easeOut(duration: 0.24)
        static let contentOut = Animation.easeOut(duration: 0.09)
        static let contentDelayGrow = 0.07
        static let contentOutDuration = 0.08
        static let contentDelayShrink = 0.14
    }

    /// The mode we're heading to (the view's `model.mode` can lag behind while content fades out).
    private var state: NotchMode = .hidden
    private var modeGeneration = 0

    func start() {
        store.onAlert = { [weak self] run, kind in self?.showAlert(AlertInfo(run: run, kind: kind)) }
        store.isPanelOpen = { [weak self] in self?.isExpanded == true }
        store.onOpenQuickChat = { [weak self] in self?.expand() }
        chat.composerIsLive = { [weak self] in
            guard let self else { return true }
            return self.isExpanded && CACurrentMediaTime() - self.lastCollapse > 0.6 && CACurrentMediaTime() - self.lastOpen > 0.3
        }

        Publishers.Merge(store.objectWillChange.map { _ in () }, chat.objectWillChange.map { _ in () })
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in DispatchQueue.main.async { self?.refresh() } }
            .store(in: &bag)
        model.$panelHeight.removeDuplicates()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.panelHeightChanged() } }
            .store(in: &bag)
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.screenChanged()
        }
        if let g = NotchGeometry.current() {
            model.geo = g
            if !wantsCompact { goHidden(g) }
        }
        startMagnet()
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        refresh()
    }

    // MARK: rects (global)

    private func wingWidth() -> CGFloat {
        let running = !store.running.isEmpty || chat.isRunning
        let unseen = store.unseenCount > 0
        var w: CGFloat = 12
        if running { w += 18 }
        if running && unseen { w += 8 }
        if unseen { w += 12 }
        return w + 12
    }

    private func compactRect(_ g: NotchGeometry) -> NSRect {
        let ear: CGFloat = 4
        if g.hasNotch {
            return NSRect(x: g.notch.minX - ear, y: g.notch.minY,
                          width: g.notch.width + wingWidth() + ear * 2, height: g.notch.height)
        }
        let w = wingWidth() + 8
        return NSRect(x: g.notch.midX - w / 2 - ear, y: g.notch.minY, width: w + ear * 2, height: g.notch.height)
    }

    private func hiddenRect(_ g: NotchGeometry) -> NSRect {
        NSRect(x: g.notch.midX - g.notch.width / 2, y: g.notch.minY, width: g.notch.width, height: g.notch.height)
    }

    private func alertRect(_ g: NotchGeometry) -> NSRect {
        let w = max(alertWidth, g.notch.width + 120) + 16
        let h = g.notch.height + alertBody
        return clamp(NSRect(x: g.notch.midX - w / 2, y: g.notch.maxY - h, width: w, height: h), g)
    }

    /// Where the panel's ears sit: under the black strip in full screen, else at the top edge.
    private func stripEarY(_ g: NotchGeometry) -> CGFloat { g.hasNotch && g.fullScreen ? g.notch.height : 0 }

    private func expandedWidth(_ g: NotchGeometry) -> CGFloat { max(panelWidth, g.notch.width + 220) + 32 }

    private func expandedRect(_ g: NotchGeometry) -> NSRect {
        let w = expandedWidth(g)
        let h = min(model.panelHeight, maxPanelHeight(g))
        return clamp(NSRect(x: g.notch.midX - w / 2, y: g.notch.maxY - h, width: w, height: h), g)
    }

    private func maxPanelHeight(_ g: NotchGeometry) -> CGFloat { min(640, g.screen.height * 0.8) }

    /// The full chat: big, centred under the notch.
    private func fullRect(_ g: NotchGeometry) -> NSRect {
        let w = min(860, g.screen.width - 120)
        let h = min(g.screen.height * 0.8, 800)
        return clamp(NSRect(x: g.notch.midX - w / 2, y: g.notch.maxY - h, width: w, height: h), g)
    }

    private func fullCanvas(_ g: NotchGeometry) -> NSRect {
        let r = fullRect(g)
        return clamp(NSRect(x: r.minX - 55, y: r.minY - 40, width: r.width + 110, height: r.height + 40), g)
    }

    /// Pull the open panel far enough and it drops open into the full chat.
    /// While the shape grows the big chat shows a light skeleton; the real list and messages
    /// fade in once it has landed, so nothing heavy is laid out mid-animation.
    func openFull() {
        FullReveal.shared.ready = false
        lastOpen = CACurrentMediaTime()
        let gen = modeGeneration + 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) { [weak self] in
            guard let self, self.state == .full, self.modeGeneration >= gen else { return }
            withAnimation(.easeOut(duration: 0.22)) { FullReveal.shared.ready = true }
        }
        actions += 1
        guard let g = NotchGeometry.current() else { return }
        model.geo = g
        if !isExpanded { installDismissMonitors() }
        chat.applyDefaultTarget(store.defaultReplyTarget)
        chat.replySeen()
        go(.full, to: fullRect(g), finalCanvas: fullCanvas(g), bottom: 26, ear: 14, earY: stripEarY(g))
        activateSnap(g)
        panel?.makeKey()
        model.focusToken += 1
    }

    /// From the full chat back to the regular panel.
    func backToPanel() {
        actions += 1
        guard state == .full, let g = NotchGeometry.current() else { return }
        go(.expanded, to: expandedRect(g), finalCanvas: bigCanvas(g), bottom: 22, ear: 12, earY: stripEarY(g))
        model.focusToken += 1
    }

    /// The window while expanded: the panel plus room below it to catch "click outside".
    private func bigCanvas(_ g: NotchGeometry) -> NSRect {
        let w = expandedWidth(g) + 110   // room to be dragged sideways
        let h = maxPanelHeight(g) + 20
        return clamp(NSRect(x: g.notch.midX - w / 2, y: g.notch.maxY - h, width: w, height: h), g)
    }

    private func clamp(_ r: NSRect, _ g: NotchGeometry) -> NSRect {
        var r = r
        r.origin.x = min(max(r.minX, g.screen.minX), g.screen.maxX - r.width)
        return r
    }

    private func local(_ r: NSRect) -> CGRect {
        CGRect(x: r.minX - canvasRect.minX, y: canvasRect.maxY - r.maxY, width: r.width, height: r.height)
    }

    // MARK: state

    private var wantsCompact: Bool { !store.running.isEmpty || store.unseenCount > 0 || chat.isRunning }

    func refresh() {
        guard let g = NotchGeometry.current() else { return }
        if model.geo != g { model.geo = g }
        switch state {
        case .expanded, .full, .alert: return
        case .hidden: if wantsCompact { goCompact(g) }
        case .compact:
            if !wantsCompact { goHidden(g) }
            else if compactRect(g) != shapeGlobal { goCompact(g) }   // wing width changed
        }
    }

    private func screenChanged() {
        guard let g = NotchGeometry.current() else { return }
        model.geo = g
        // re-place without animation
        generation += 1
        switch state {
        case .hidden: place(canvas: magnetCanvas(idleCanvas(g)), shape: hiddenRect(g), animated: false)
        case .compact: place(canvas: magnetCanvas(compactRect(g)), shape: compactRect(g), animated: false)
        case .alert: place(canvas: alertRect(g), shape: alertRect(g), animated: false)
        case .expanded: place(canvas: bigCanvas(g), shape: expandedRect(g), animated: false)
        case .full: place(canvas: fullCanvas(g), shape: fullRect(g), animated: false)
        }
        if isExpanded { activateSnap(g) }
    }

    private func goCompact(_ g: NotchGeometry) {
        go(.compact, to: compactRect(g), finalCanvas: magnetCanvas(compactRect(g)), bottom: 10, ear: 4)
    }

    /// Idle: the window stays as an invisible stand-in for the notch (black on the black
    /// hardware notch), so clicking the notch opens the panel. Without a notch it is a
    /// transparent hit area in the middle of the menu bar.
    private func idleCanvas(_ g: NotchGeometry) -> NSRect {
        g.hasNotch ? g.notch : NSRect(x: g.notch.midX - 70, y: g.notch.minY, width: 140, height: g.notch.height)
    }

    private func goHidden(_ g: NotchGeometry) {
        go(.hidden, to: hiddenRect(g), finalCanvas: magnetCanvas(idleCanvas(g)), bottom: 8, ear: 0)
    }

    /// Where a click opens the panel while it's closed: the notch plus some room on each side,
    /// full menu-bar height (no notch: a strip in the middle of the menu bar).
    private func hotZoneRect(_ g: NotchGeometry) -> NSRect {
        let base = g.hasNotch ? g.notch : idleCanvas(g)
        return base.insetBy(dx: -28, dy: 0)
    }

    /// Room around the resting shape for the droplet. Transparent pixels pass clicks
    /// through to whatever is underneath, so this doesn't block anything.
    private func magnetCanvas(_ r: NSRect) -> NSRect {
        let side = NotchShape.sideReach + 40
        return NSRect(x: r.minX - side, y: r.minY - NotchShape.dropRoom, width: r.width + side * 2, height: r.height + NotchShape.dropRoom)
    }

    // MARK: magnetic droplet

    private var mouseMonitors: [Any] = []
    private var dropActive = false

    private func startMagnet() {
        let moved: () -> Void = { [weak self] in self?.mouseMoved() }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged], handler: { [weak self] e in
            moved()
            if e.type == .mouseMoved { self?.pushAgainstTop(e) }
            self?.hoverCheck()
        }) {
            mouseMonitors.append(m)
        }
        if let m = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved], handler: { [weak self] e in
            moved(); self?.pushAgainstTop(e); self?.hoverCheck(); return e
        }) {
            mouseMonitors.append(m)
        }
        // Safety net for the very top pixel row: there macOS sometimes hands the click to the
        // menu bar instead of our window. A click in the hot zone opens the panel either way.
        if let m = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown], handler: { [weak self] _ in
            self?.clickNearNotch()
        }) { mouseMonitors.append(m) }
    }

    private func clickNearNotch() {
        guard let g = NotchGeometry.current() else { return }
        let m = NSEvent.mouseLocation
        dlog("click went to another app at \(Int(m.x)),\(Int(m.y)) (state \(state))")
        // the same click may already have closed it (the "click outside" monitor): it's a toggle, not a reopen
        if CACurrentMediaTime() - lastCollapse < 0.3 { return }
        if isExpanded {
            // open: only the screen's very top row reaches us this way (the rest is our own window)
            let zone = hotZoneRect(g)
            if m.y >= g.screen.maxY - 1.5, m.x >= zone.minX, m.x <= zone.maxX { collapse() }
            return
        }
        guard state == .hidden || state == .compact else { return }
        // Closed: a click anywhere on the notch or its hot zone opens it, even when macOS hands the
        // click to the menu bar. That happens at the very top row, and also after the notch changed
        // shape under a cursor that hasn't moved since: the window server keeps its old idea of
        // which window is under the cursor until the mouse moves.
        var zone = hotZoneRect(g).union(shapeGlobal)
        zone.size.height = g.screen.maxY - zone.minY + 2
        if zone.contains(m) { expand() }
    }
    private var lastCollapse: CFTimeInterval = 0

    // MARK: push up to open

    /// Throw the cursor up against the top edge near the notch and keep pushing: once the
    /// cursor is pinned there, macOS still reports how far the mouse moves. Upward push is added
    /// up over a short window; a quick, firm push opens the notch, a slow drift never does.
    private var pushes: [(t: CFTimeInterval, dy: CGFloat)] = []
    private var lastPushOpen: CFTimeInterval = 0
    private enum Push {
        static let window: CFTimeInterval = 0.25   // only the last quarter second counts
        static let needed: CGFloat = 110           // points of upward push in that time (~440 pt/s)
        static let settle: CFTimeInterval = 0.3    // be in the menu bar this long before pushes count
        static let reachSide: CGFloat = 140        // beside the notch, on each side
    }

    private var inBarSince: CFTimeInterval?
    private var pushBoost: CGFloat = 0

    private func pushAgainstTop(_ e: NSEvent) {
        guard let g = model.geo else { return }
        let m = NSEvent.mouseLocation
        let now0 = CACurrentMediaTime()
        // Intent: resting in the menu bar and then pushing up means "open". Flying up from the
        // middle of the screen and overshooting into the edge doesn't: those pushes only count
        // once the cursor has been in the menu bar for a moment.
        if m.y >= g.screen.maxY - max(g.notch.height, 24) {
            if inBarSince == nil { inBarSince = now0 }
        } else {
            inBarSince = nil
        }
        guard state == .hidden || state == .compact else { pushes.removeAll(); return }
        guard let since = inBarSince, now0 - since >= Push.settle else { pushes.removeAll(); pushBoost = 0; return }
        guard m.y >= g.screen.maxY - 2, abs(m.x - g.notch.midX) < g.notch.width / 2 + Push.reachSide else {
            pushes.removeAll(); pushBoost = 0; return
        }
        let up = -e.deltaY                                  // deltaY is positive when moving down
        if up <= 0 { if up < -1 { pushes.removeAll(); pushBoost = 0 }; return }
        let now = CACurrentMediaTime()
        pushes.append((now, up))
        pushes.removeAll { now - $0.t > Push.window }
        let total = pushes.reduce(0) { $0 + $1.dy }

        // feel it build: the droplet sinks a little as you push (applied in mouseMoved, which
        // owns the droplet; two writers fighting over it made it flicker)
        pushBoost = min(1, total / Push.needed)
        if total >= Push.needed, now - lastPushOpen > 1, now - lastCollapse > 0.4 {
            lastPushOpen = now
            pushes.removeAll(); pushBoost = 0
            dlog("pushed up against the top → open")
            expand()
            openedByPush = true
            pushOpenedAt = now
        }
    }

    // MARK: hover-to-close (only after a push-open)

    /// Opened by pushing the cursor up: it's a peek, so it closes again when the cursor leaves
    /// the notch's shape. A click inside turns it into a normal open notch; typing doesn't: an
    /// unsent message holds it open, and once it's sent, leaving closes it again.
    private(set) var openedByPush = false
    private var pushOpenedAt: CFTimeInterval = 0

    func engaged() { openedByPush = false }

    func hoverCheck() {
        guard openedByPush else { return }
        guard isExpanded else { openedByPush = false; return }
        let m = NSEvent.mouseLocation
        // the shape as drawn right now, reaching up to the screen's very top edge
        var r = shapeGlobal
        r.size.height += 2
        if r.contains(m) { return }
        if chat.canSend || ChatSearch.shared.isOpen { return }   // writing or searching: don't lose the moment
        // give it a moment to finish opening under a cursor that's still at the edge
        guard CACurrentMediaTime() - pushOpenedAt > 0.35 else { return }
        dlog("left the push-opened notch → close")
        openedByPush = false
        collapse()
    }

    /// The bottom edge of the notch reaches toward a nearby cursor like a drop of water:
    /// the closer you get, the deeper it hangs; it follows you sideways with a liquid lag.
    private func mouseMoved() {
        guard state == .hidden || state == .compact, model.mode == state, let g = model.geo else { relaxDrop(); return }
        let m = NSEvent.mouseLocation
        let body = shapeGlobal
        guard body.width > 0, g.screen.contains(m) || m.y >= g.screen.maxY - 1 else { relaxDrop(); return }

        // Only a cursor coming from below, close to the notch, makes it reach out. Up in the
        // menu bar (level with the notch) it stays still: that's where you use the menu bar.
        let reach: CGFloat = 46, side: CGFloat = NotchShape.sideReach + 24
        let below = body.minY - m.y                                      // > 0 under the shape
        let outside = max(body.minX + 8 - m.x, 0, m.x - (body.maxX - 8)) // sideways distance past the ends
        guard below > 0, below < reach, outside < side else { relaxDrop(); return }

        let v = 1 - below / reach
        let h = 1 - outside / side
        var t = max(0, min(1, v * h))
        t = t * t * (3 - 2 * t)                                          // smoothstep

        let depth = min(NotchShape.dropRoom - 1, 1 + 3 * t)   // a subtle swell, deeper as you come close
        let width = 120 + 50 * t                        // a broad belly centred under the cursor
        // under the notch it follows you exactly; beside it, it reaches out toward you
        let x = min(max(m.x, body.minX - NotchShape.sideReach), body.maxX + NotchShape.sideReach) - body.minX
        if !dropActive {
            dropActive = true
            var tr = Transaction(); tr.disablesAnimations = true
            withTransaction(tr) { model.dropX = x }          // appear under the cursor, don't slide in
        }
        withAnimation(.interactiveSpring(response: 0.26, dampingFraction: 0.58)) {
            model.dropX = x
            model.dropDepth = depth
            model.dropWidth = width
        }
    }

    private func relaxDrop() {
        guard dropActive else { return }
        dropActive = false
        // let go like water: a quick, slightly wobbly retreat
        withAnimation(.spring(response: 0.34, dampingFraction: 0.45)) {
            model.dropDepth = 0
            model.dropWidth = 220
        }
    }

    private var lastOpen: CFTimeInterval = 0

    func expand() {
        let t0 = CACurrentMediaTime()
        defer { FrameMeter.shared.mark("expand()", (CACurrentMediaTime() - t0) * 1000) }
        actions += 1
        guard let g = NotchGeometry.current() else { return }
        if !isExpanded { lastOpen = CACurrentMediaTime() }
        alertWork?.cancel()
        alertQueue.removeAll()
        model.geo = g
        guard !isExpanded else { focusComposer(); return }
        let t1 = CACurrentMediaTime()
        chat.applyDefaultTarget(store.defaultReplyTarget)
        FrameMeter.shared.mark("defaultTarget", (CACurrentMediaTime() - t1) * 1000)
        model.stretch = 0
        model.dragX = 0
        go(.expanded, to: expandedRect(g), finalCanvas: bigCanvas(g), bottom: 22, ear: 12, earY: stripEarY(g))
        panel?.makeKey()
        model.focusToken += 1
        installDismissMonitors()
        activateSnap(g)
        for r in store.finished where r.isQuickChat { store.markSeen(r) }
    }

    func collapse() {
        actions += 1
        SnapController.shared.deactivate()
        setSeeThrough(forSelection: nil)
        guard isExpanded, let g = NotchGeometry.current() else { return }
        ChatSearch.shared.close(refocus: false)
        lastCollapse = CACurrentMediaTime()
        openedByPush = false
        inBarSince = nil; pushes.removeAll(); pushBoost = 0
        PreviewController.shared.close()
        removeDismissMonitors()
        panel?.resignKey()
        if wantsCompact { goCompact(g) } else { goHidden(g) }
    }

    func toggle() { isExpanded ? collapse() : expand() }

    /// While open, dragging anywhere else on this screen frames a screenshot for the chat.
    private func activateSnap(_ g: NotchGeometry) {
        // Putting a full-screen window up is real work for the window server: do it once the
        // opening animation is over, not during it (measured: it cost frames).
        let gen = modeGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self, self.isExpanded, self.modeGeneration == gen else { return }
            self.activateSnapNow(g)
        }
    }

    private func activateSnapNow(_ g: NotchGeometry) {
        guard let s = NSScreen.screens.first(where: { $0.frame == g.screen }) ?? NSScreen.main else { return }
        SnapController.shared.activate(on: s)
    }

    /// While a screenshot frame overlaps the open notch, the notch turns see-through
    /// so it's clear it isn't part of the shot (it never is: our windows are left out).
    private var seeThrough = false
    func setSeeThrough(forSelection r: NSRect?) {
        let want = r.map { isExpanded && $0.intersects(shapeGlobal.insetBy(dx: -2, dy: -2)) } ?? false
        guard want != seeThrough, let p = panel else { return }
        seeThrough = want
        NSAnimationContext.runAnimationGroup { c in
            c.duration = want ? 0.16 : 0.24
            c.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            p.animator().alphaValue = want ? 0.14 : 1
        }
    }

    /// Tab / ⇧Tab: step through your recent chats like browser tabs (wraps around).
    func cycleChat(backwards: Bool) {
        let list = store.recentChats
        guard !list.isEmpty, !chat.isRunning else { return }
        let i = list.firstIndex(where: { $0.id == chat.target?.id })
        let next: Int
        if let i { next = (i + (backwards ? -1 : 1) + list.count) % list.count }
        else { next = backwards ? list.count - 1 : 0 }
        withAnimation(.spring(duration: 0.25)) { chat.choose(list[next]) }
        if state == .full { store.markSeen(list[next]) }
        focusComposer()
    }

    func debugToggleFull() { state == .full ? backToPanel() : (isExpanded ? openFull() : expand()) }

    /// What dragging up shrinks toward: the panel from the big chat, the notch from the panel.
    private func updateDragTarget() {
        guard let g = model.geo else { return }
        switch state {
        case .full: model.dragTarget = expandedRect(g).size
        case .expanded: model.dragTarget = (wantsCompact ? compactRect(g) : hiddenRect(g)).size
        default: model.dragTarget = .zero
        }
    }

    /// When a pull-up is let go: start the next shape from exactly where the finger left it.
    private func carryDraggedShape() {
        let w = model.stretchedWidth - abs(model.dragX) * 0.12
        let h = max(model.geo?.notch.height ?? 0, model.shape.height + model.stretch)
        model.shape = CGRect(x: model.shape.midX - w / 2, y: model.shape.minY, width: w, height: h)
        model.stretch = 0
    }

    /// The screen the notch is on.
    var screen: NSScreen? {
        guard let g = model.geo else { return nil }
        return NSScreen.screens.first(where: { $0.frame == g.screen })
    }

    /// Where a new screenshot lands: the left end of the chat box (global coordinates).
    func composerDropPoint() -> NSPoint? {
        guard isExpanded, shapeGlobal.width > 0 else { return nil }
        let left = state == .full ? shapeGlobal.minX + 24 + 214 + 16 : shapeGlobal.minX + PanelView.side
        let fromBottom: CGFloat = state == .full ? 50 : (store.running.isEmpty && store.finished.isEmpty ? 64 : 46)
        return NSPoint(x: left + 40, y: shapeGlobal.minY + fromBottom)
    }

    func focusComposer() {
        panel?.makeKey()
        model.focusToken += 1
    }

    private func panelHeightChanged() {
        guard state == .expanded, let g = NotchGeometry.current() else { return }
        go(.expanded, to: expandedRect(g), finalCanvas: bigCanvas(g), bottom: 22, ear: 12, earY: stripEarY(g))
    }

    /// Click on the spinner: go to the chat that's working (one that needs you first, else the
    /// most recently active). Only a quick chat running here? Then open the panel.
    func openRunning() {
        actions += 1
        let others = store.running.filter { !$0.isQuickChat }
        guard let r = others.first(where: { $0.needsYou }) ?? others.max(by: { $0.lastEventAt < $1.lastEventAt }) else {
            expand(); return
        }
        store.markSeen(r)
        if store.isLookingAt(r) { expand(); return }     // already in front of you: show the notch instead
        store.open(r)
    }

    /// Click on the red dot: go straight to the oldest finished chat you haven't seen.
    func jumpToNextFinished() {
        actions += 1
        guard let next = store.finished.last else { return }   // `finished` is newest first
        // clicking for a chat that's already on screen would look like nothing happened
        if store.isLookingAt(next) { store.markSeen(next); expand(); return }
        store.open(next)
    }

    // MARK: dragging (it behaves like water)

    /// Resistance when pulling past the resting size: gives a little, then less and less.
    private func rubber(_ d: CGFloat, limit: CGFloat) -> CGFloat { limit * (1 - exp(-d / (limit * 3))) }

    func dragChanged(_ d: CGSize) {
        let dy = d.height
        switch state {
        case .full:
            let v = dy < 0 ? dy * 0.9 : rubber(dy, limit: 18)
            let x = (d.width < 0 ? -1 : 1) * rubber(abs(d.width), limit: 30)
            withAnimation(.interactiveSpring(response: 0.16, dampingFraction: 0.86)) {
                model.stretch = v
                model.dragX = x
            }
        case .expanded:
            // pulling down gives more room now: past ~70pt it drops open into the full chat
            let v = dy < 0 ? dy * 0.92 : rubber(dy, limit: 80)
            let x = (d.width < 0 ? -1 : 1) * rubber(abs(d.width), limit: 36)
            withAnimation(.interactiveSpring(response: 0.16, dampingFraction: 0.86)) {
                model.stretch = v
                model.dragX = x
            }
        case .hidden, .compact:
            guard dy > 0 else { return }
            dropActive = true
            if let w = panel?.mouseLocationOutsideOfEventStream.x, model.dropDepth < 1 {
                var t = Transaction(); t.disablesAnimations = true
                withTransaction(t) { model.dropX = w - model.shape.minX }
            }
            withAnimation(.interactiveSpring(response: 0.18, dampingFraction: 0.7)) {
                model.dropDepth = min(NotchShape.dropRoom - 1, 3 + rubber(dy, limit: 16))
                model.dropWidth = 200 + min(dy, 80)
            }
        case .alert: break
        }
    }

    func dragEnded(_ d: CGSize, predicted p: CGSize) {
        let dy = d.height, predicted = p.height
        switch state {
        case .full:
            if dy < -70 || predicted < -220 {
                // carry the pulled-up size into the next shape, like water finding its level
                var t = Transaction(); t.disablesAnimations = true
                withTransaction(t) { carryDraggedShape() }
                withAnimation(Motion.shrink) { model.dragX = 0 }
                if dy < -320 || predicted < -700 { collapse() } else { backToPanel() }
            } else {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.64)) {
                    model.stretch = 0
                    model.dragX = 0
                }
            }
            return
        case .expanded:
            if dy > 70 || predicted > 240 {
                var t = Transaction(); t.disablesAnimations = true
                withTransaction(t) {
                    model.shape.size.height += model.stretch
                    model.stretch = 0
                }
                withAnimation(Motion.grow) { model.dragX = 0 }
                openFull()
                return
            }
            if dy < -50 || predicted < -140 {
                // let it go: keep the pulled-up size as the starting point and close from there
                var t = Transaction(); t.disablesAnimations = true
                withTransaction(t) { carryDraggedShape() }
                withAnimation(Motion.shrink) { model.dragX = 0 }
                collapse()
            } else {
                // settle back like water: a soft overshoot, then still
                withAnimation(.spring(response: 0.42, dampingFraction: 0.64)) {
                    model.stretch = 0
                    model.dragX = 0
                }
            }
        case .hidden, .compact:
            if dy > 30 || predicted > 90 || hypot(d.width, d.height) < 14 {
                dropActive = false
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { model.dropDepth = 0 }
                expand()
            } else {
                relaxDrop()
            }
        case .alert: break
        }
    }

    // MARK: alerts

    func showAlert(_ a: AlertInfo) {
        guard !isExpanded else { return }                  // the open panel already shows it
        // quiet mode: finished chats only turn the spinner into a dot (needing your OK still alerts)
        if store.subtleFinish && a.kind != .waiting { refresh(); return }
        if case .alert = state { alertQueue.append(a); return }
        presentAlert(a)
    }

    private func presentAlert(_ a: AlertInfo) {
        guard let g = NotchGeometry.current() else { return }
        let rect = alertRect(g)
        go(.alert(a), to: rect, finalCanvas: magnetCanvas(rect), bottom: 16, ear: 10, earY: stripEarY(g))
        drip(atX: rect.width / 2)
        scheduleAlertEnd(after: a.kind == .waiting ? 10 : 8)
    }

    /// A drop forms under the alert as it lands, then pulls back in — like a drip.
    private func drip(atX x: CGFloat) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            guard let self, case .alert = self.state else { return }
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { self.model.dropX = x; self.model.dropWidth = 160 }
            withAnimation(.spring(response: 0.22, dampingFraction: 0.75)) { self.model.dropDepth = 8 }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) { [weak self] in
                guard let self, case .alert = self.state else { return }
                withAnimation(.spring(response: 0.55, dampingFraction: 0.42)) { self.model.dropDepth = 0 }
            }
        }
    }

    private func scheduleAlertEnd(after s: TimeInterval) {
        alertWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, !self.hoveringAlert else { return }
            self.endAlert()
        }
        alertWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: w)
    }

    func alertHover(_ h: Bool) {
        hoveringAlert = h
        if h { alertWork?.cancel() } else { scheduleAlertEnd(after: 2) }
    }

    func endAlert() {
        guard case .alert = state else { return }
        hoveringAlert = false
        if !alertQueue.isEmpty { presentAlert(alertQueue.removeFirst()); return }
        guard let g = NotchGeometry.current() else { return }
        if wantsCompact { goCompact(g) } else { goHidden(g) }
    }

    func alertTapped(_ a: AlertInfo) {
        alertQueue.removeAll()
        endAlert()
        store.open(a.run)
    }

    // MARK: morphing

    private func ensurePanel() -> NotchPanel {
        if let p = panel { return p }
        let p = NotchPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                           backing: .buffered, defer: false)
        p.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 2)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.hidesOnDeactivate = false
        p.isMovable = false
        p.becomesKeyOnlyIfNeeded = false
        p.acceptsMouseMovedEvents = true
        p.contentView = FirstClickHostingView(rootView: NotchRootView(model: model).environment(\.colorScheme, .dark))
        panel = p
        return p
    }

    /// One window size for every mode: big enough for the full chat, the panel, the alert and
    /// the droplet. Resizing the window mid-animation caused one-frame jumps when opening and
    /// closing quickly; with a fixed stage only the shape moves. Transparent pixels pass clicks
    /// through, so the extra room blocks nothing.
    private func stage(_ g: NotchGeometry) -> NSRect {
        let wing = NSRect(x: g.notch.minX - 4, y: g.notch.minY, width: max(g.notch.width, 140) + 100, height: g.notch.height)
        return fullCanvas(g).union(bigCanvas(g)).union(magnetCanvas(wing)).union(magnetCanvas(alertRect(g)))
            .union(magnetCanvas(idleCanvas(g)))
    }

    private func setCanvas(_ requested: NSRect) {
        let r = model.geo.map { stage($0) } ?? requested
        guard r != canvasRect || panel == nil else { return }
        canvasRect = r
        if let g = model.geo {
            let e = expandedRect(g)
            model.panelFrame = local(NSRect(x: e.minX, y: g.notch.maxY - maxPanelHeight(g), width: e.width, height: maxPanelHeight(g)))
        }
        model.canvas = r.size
        if let g = model.geo { model.hotZone = local(hotZoneRect(g)) }
        ensurePanel().setFrame(r, display: true)
    }

    private func place(canvas: NSRect, shape: NSRect, animated: Bool) {
        setCanvas(canvas)
        shapeGlobal = shape
        model.shape = local(shape)
        model.content = local(shape)
        ensurePanel().orderFrontRegardless()
    }

    /// Animate the shape to `target`. The window first grows to fit both the old and the
    /// new shape, and shrinks to `finalCanvas` once the animation is over.
    /// The choreographer: every change of mode goes through here.
    ///   growing  → content hides instantly, the shape springs open, content comes into focus right after
    ///   shrinking → content fades out first, then the shape tucks away without bounce
    ///   same mode → only the shape adjusts (e.g. the panel gets taller)
    private func go(_ mode: NotchMode, to target: NSRect, finalCanvas: NSRect?, bottom: CGFloat, ear: CGFloat,
                    earY: CGFloat = 0, completion: (() -> Void)? = nil) {
        if mode == state && mode == model.mode {
            modeGeneration += 1          // cancels a half-finished close that would hide the content
            morph(to: target, finalCanvas: finalCanvas, bottom: bottom, ear: ear, earY: earY,
                  animation: Motion.resize, completion: completion)
            if !model.contentShown { withAnimation(Motion.contentIn) { model.contentShown = true } }
            ensureContentVisible()
            return
        }
        // Every change of mode, the same calm choreography:
        //   1. the old content fades out quickly while the shape starts moving
        //   2. once it's invisible, the view swaps (and is laid out once, at its final size)
        //   3. the new content fades in as the shape lands
        // Nothing vanishes in a single frame, nothing is wiped in by the growing shape, and no view
        // is re-laid out at a size it isn't meant for.
        FrameMeter.shared.measure("\(state) → \(mode)", on: panel?.contentView)
        state = mode
        modeGeneration += 1
        updateDragTarget()
        if mode != .hidden && mode != .compact { dropActive = false; model.dropDepth = 0 }
        let gen = modeGeneration
        defer { ensureContentVisible() }
        let from = shapeGlobal
        let growing = from == .zero || target.width * target.height > from.width * from.height + 1
        let hadContent = model.mode != .hidden && model.contentShown

        if hadContent { withAnimation(Motion.contentOut) { model.contentShown = false } }
        morph(to: target, finalCanvas: finalCanvas, bottom: bottom, ear: ear, earY: earY,
              animation: growing ? Motion.grow : Motion.shrink, updateContent: false, completion: completion)

        let swap = { [weak self] in
            guard let self, self.modeGeneration == gen else { return }
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) {
                self.model.mode = mode
                self.model.content = self.local(target)
            }
        }
        if hadContent {
            DispatchQueue.main.asyncAfter(deadline: .now() + Motion.contentOutDuration + 0.01, execute: swap)
        } else {
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { model.contentShown = false }
            swap()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (growing ? 0.19 : 0.15)) { [weak self] in
            guard let self, self.modeGeneration == gen else { return }
            withAnimation(Motion.contentIn) { self.model.contentShown = true }
        }
    }

    /// Safety net: once the dust settles, the content of the current mode is always visible
    /// and in sync with where we're heading. A blank black notch must never stay on screen.
    private func ensureContentVisible() {
        let gen = modeGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.modeGeneration == gen else { return }
            if self.model.mode != self.state {
                var t = Transaction(); t.disablesAnimations = true
                withTransaction(t) { self.model.mode = self.state }
            }
            if !self.model.contentShown { withAnimation(Motion.contentIn) { self.model.contentShown = true } }
        }
    }

    private func morph(to target: NSRect, finalCanvas: NSRect?, bottom: CGFloat, ear: CGFloat, earY: CGFloat = 0,
                       animation: Animation, updateContent: Bool = true, completion: (() -> Void)? = nil) {
        let p = ensurePanel()
        let wasVisible = p.isVisible
        var from = shapeGlobal
        if !wasVisible || from == .zero, let g = model.geo { from = hiddenRect(g) }

        // the stage only changes with the screen; then (and on first show) start from `from`
        let before = canvasRect
        setCanvas(target)
        if canvasRect != before || !wasVisible {
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) {
                model.shape = local(from)
            }
        }
        if !wasVisible { p.orderFrontRegardless() }

        shapeGlobal = target
        if updateContent { model.content = local(target) }
        withAnimation(animation) {
            model.shape = local(target)
            model.bottomRadius = bottom
            model.earRadius = ear
            model.earY = earY
        }

        generation += 1
        let gen = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self, self.generation == gen else { return }
            completion?()
        }
    }

    // MARK: dismissal

    private func installDismissMonitors() {
        removeDismissMonitors()
        if let m = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            self?.collapse()
        }) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: [.keyDown], handler: { [weak self] e in
            // typing doesn't pin a push-opened notch: it stays while a message is unsent, then
            // closes on hover-out again (see hoverCheck)
            if PreviewController.shared.isOpen { return e }                            // the viewer handles its keys
            if e.keyCode == 96 { return nil }   // F5 (the dictation key): text fields turn it into a word-completion list
            let search = ChatSearch.shared
            let cmd = e.modifierFlags.contains(.command)
            if cmd, e.charactersIgnoringModifiers == "k" { search.toggle(); return nil }   // ⌘K: find a chat
            if search.isOpen {
                switch e.keyCode {
                case 125: search.move(1); return nil                                     // ↓
                case 126: search.move(-1); return nil                                    // ↑
                case 36, 76: search.pickSelected(); return nil                           // ↩
                case 53: search.close(); return nil                                      // esc: back, not shut
                case 48: search.move(e.modifierFlags.contains(.shift) ? -1 : 1); return nil   // Tab / ⇧Tab
                default: break
                }
                if e.modifierFlags.contains(.control), e.charactersIgnoringModifiers == "n" { search.move(1); return nil }
                if e.modifierFlags.contains(.control), e.charactersIgnoringModifiers == "p" { search.move(-1); return nil }
                if cmd, e.charactersIgnoringModifiers == "n" { search.close(refocus: false) }
            }
            if e.keyCode == 48, e.modifierFlags.isDisjoint(with: [.command, .option]) {    // Tab / ⇧Tab (⌃Tab too)
                self?.cycleChat(backwards: e.modifierFlags.contains(.shift))
                return nil
            }
            if e.keyCode == 53 {                                                        // Esc
                if SnapController.shared.isSelecting { SnapController.shared.cancel() } else { self?.collapse() }
                return nil
            }
            if e.modifierFlags.contains(.command), e.charactersIgnoringModifiers == "v",   // paste a picture
               self?.chat.pasteImage() == true {
                self?.model.focusToken += 1
                return nil
            }
            if e.modifierFlags.contains(.command), e.charactersIgnoringModifiers == "n" {  // ⌘N
                self?.chat.startNewChat(); self?.model.focusToken += 1; return nil
            }
            return e
        }) { monitors.append(m) }
        let nc = NSWorkspace.shared.notificationCenter
        observers.append(nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if app?.bundleIdentifier != ownBundleID { self?.collapse() }
        })
        observers.append(nc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.collapse()
        })
    }

    private func removeDismissMonitors() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        observers.removeAll()
    }
}

// MARK: - Root view

struct NotchRootView: View {
    @ObservedObject var model: NotchModel
    @Namespace private var composerSpace

    var body: some View {
        ZStack(alignment: .topLeading) {
            if model.mode == .hidden || model.mode == .compact {
                // generous, invisible hot zone: the whole notch height (right up to the screen's
                // top pixel) and a bit to either side. Barely-there alpha so it still catches clicks.
                Color.black.opacity(0.012)
                    .frame(width: model.hotZone.width, height: model.hotZone.height)
                    .contentShape(Rectangle())
                    .onTapGesture { NotchController.shared.expand() }
                    .notchDrag()
                    .offset(x: model.hotZone.minX, y: model.hotZone.minY)
            }

            shape
                .fill(Color.black)
                .frame(width: stretchedWidth, height: stretchedHeight + NotchShape.dropRoom)
                .contentShape(shape)
                .onTapGesture { NotchController.shared.expand() }
                .notchDrag()
                .offset(x: shapeX, y: model.shape.minY)

            // The content sits in a box that is exactly the (animated) shape, clipped with a plain
            // bottom-rounded rectangle. (Masking with the custom notch shape and blurring the
            // content cost an extra full render pass every frame: that was the stutter.)
            ZStack(alignment: .topLeading) {
                if let g = model.geo {
                    let active = model.mode == .expanded
                    PanelView(model: model, geo: g)     // same inputs every time: never rebuilt on open/close
                        .frame(width: model.panelFrame.width, height: model.panelFrame.height, alignment: .top)
                        .opacity(active && model.contentShown ? Double(max(0, 1 + model.stretch / 110)) : 0)
                        .scaleEffect(active && model.contentShown ? 1 : 0.97, anchor: .top)
                        .allowsHitTesting(active)
                        .offset(x: model.panelFrame.minX + contentShift.width - shapeX,
                                y: model.panelFrame.minY + contentShift.height - model.shape.minY)
                }
                content
                    .frame(width: model.content.width, height: model.content.height, alignment: .top)
                    .opacity(model.contentShown ? Double(max(0, 1 + model.stretch / 110)) : 0)
                    .scaleEffect(model.contentShown ? 1 : 0.97, anchor: .top)
                    .offset(x: model.content.minX + contentShift.width - shapeX,
                            y: model.content.minY + contentShift.height - model.shape.minY)
            }
            .frame(width: stretchedWidth, height: stretchedHeight, alignment: .topLeading)
            .clipShape(BodyClip(inset: model.earRadius, radius: max(0, model.bottomRadius - 2)))
            .offset(x: shapeX, y: model.shape.minY)
        }
        .frame(width: model.canvas.width, height: model.canvas.height, alignment: .topLeading)
    }

    /// While dragged the body follows the finger; pulled down it also widens a touch,
    /// like a drop of water getting heavier.
    private var stretchedHeight: CGFloat {
        max(model.geo?.notch.height ?? 0, model.shape.height + model.stretch)
    }
    private var stretchedWidth: CGFloat { model.stretchedWidth }
    private var shapeX: CGFloat { model.shape.minX - (stretchedWidth - model.shape.width) / 2 + model.dragX }
    /// The content rides along with the shape: sideways 1:1, and about half of the vertical pull.
    private var contentShift: CGSize { CGSize(width: model.dragX, height: model.stretch * 0.5) }

    private var shape: NotchShape {
        NotchShape(bottomRadius: model.bottomRadius, earRadius: model.earRadius, earY: model.earY,
                   dropX: model.dropX, dropDepth: model.dropDepth, dropWidth: model.dropWidth,
                   liquid: model.mode == .hidden || model.mode == .compact)
    }

    @ViewBuilder private var content: some View {
        if let g = model.geo {
            switch model.mode {
            case .hidden:
                Color.clear
            case .compact:
                CompactView(geo: g, earInset: 4)
            case .alert(let a):
                AlertView(alert: a, geo: g)
            case .expanded:
                Color.clear                       // the panel itself is always there (see panelFrame)
            case .full:
                FullChatView(model: model, geo: g)
                    .environment(\.composerSpace, composerSpace)
                    .transition(.opacity)
            }
        }
    }
}

/// The black body without its ears: content is clipped to this, so nothing can ever show
/// outside the shape (a plain rectangle let content peek past the curved sides mid-morph).
struct BodyClip: Shape {
    var inset: CGFloat
    var radius: CGFloat
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(inset, radius) }
        set { inset = newValue.first; radius = newValue.second }
    }
    func path(in r: CGRect) -> Path {
        let b = r.insetBy(dx: min(inset, r.width / 4), dy: 0)
        let k = min(radius, b.width / 2, b.height / 2)
        return UnevenRoundedRectangle(bottomLeadingRadius: k, bottomTrailingRadius: k, style: .continuous).path(in: b)
    }
}

/// Empty space that still moves the whole thing like water: drag up to close, down to grow.
struct DragSurface: View {
    var body: some View {
        Color.black.opacity(0.001)
            .contentShape(Rectangle())
            .notchDrag()
    }
}

/// A badge in the wing: one fixed box (22 × 24) is both the hover and the click area, and
/// only the glyph inside it grows. (Before, the hover area grew with the glyph, so its edge
/// flickered in and out, and it didn't match the click area.)
private struct HoverGrow: ViewModifier {
    var scale: CGFloat
    @State private var hover = false
    func body(content: Content) -> some View {
        content
            .scaleEffect(hover ? scale : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: hover)
            .frame(width: 22, height: 24)
            .contentShape(Rectangle())
            .onHover { hover = $0 }
    }
}

extension View {
    func hoverGrow(scale: CGFloat = 1.35) -> some View { modifier(HoverGrow(scale: scale)) }

    /// Drag to open / close / stretch the notch.
    func notchDrag() -> some View {
        gesture(DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .onChanged { NotchController.shared.dragChanged($0.translation) }
            .onEnded { NotchController.shared.dragEnded($0.translation, predicted: $0.predictedEndTranslation) })
    }
}

// MARK: - Compact wing

struct CompactView: View {
    @ObservedObject var store = RunStore.shared
    @ObservedObject var chat = QuickChat.shared
    let geo: NotchGeometry
    let earInset: CGFloat
    @State private var hover = false

    var body: some View {
        let running = store.running.count + (chat.isRunning && !store.running.contains { $0.isQuickChat } ? 1 : 0)
        HStack(spacing: 0) {
            if geo.hasNotch { Color.clear.frame(width: earInset + geo.notch.width) }
            HStack(spacing: 2) {
                // the spinning ring while chats run; when the last one finishes it contracts
                // into a small white dot (click it to go to that chat)
                if running > 0 || store.unseenCount > 0 {
                    RingDot(count: running, waiting: store.isWaiting, dot: running == 0, pulse: store.pulseWhileRunning)
                        .hoverGrow(scale: running == 0 ? 1.35 : 1.12)
                        .onTapGesture {
                            if running == 0 { NotchController.shared.jumpToNextFinished() } else { NotchController.shared.openRunning() }
                        }
                        .help(running == 0 ? (store.unseenCount == 1 ? "Open the finished chat" : "Open the next finished chat")
                                           : "Go to the chat that's working")
                }
                if running > 0 && store.unseenCount > 0 {
                    Circle().fill(Color.finishedDot)
                        .frame(width: 6, height: 6)
                        .hoverGrow()
                        .onTapGesture { NotchController.shared.jumpToNextFinished() }
                        .help(store.unseenCount == 1 ? "Open the finished chat" : "Open the next finished chat")
                        .transition(.scale(scale: 0.2).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { NotchController.shared.expand() }
        .notchDrag()
        .brightness(hover ? 0.12 : 0)
        .onHover { hover = $0 }
        .animation(.spring(duration: 0.3), value: running)
        .animation(.spring(duration: 0.3), value: store.unseenCount)
    }
}

/// The running ring, which contracts into a small white dot when the last chat finishes:
/// the ring shrinks while its stroke thickens inward until it's a solid dot.
struct RingDot: View {
    let count: Int
    var waiting = false
    var dot: Bool
    var pulse = false
    @State private var shown = 1

    var body: some View {
        if pulse { pulseDot } else { ring }
    }

    /// The other look: one small dot. White and gently pulsing while working (like Claude's own
    /// "working" indicator), amber when a chat needs you, steady blue once it's done.
    private var pulseDot: some View {
        Circle()
            .fill(dot ? Color.finishedDot : (waiting ? Color.needsYou : Color.white))
            .frame(width: 6, height: 6)
            .phaseAnimator(dot ? [1.0] : [1.0, 0.28]) { c, o in c.opacity(o) } animation: { _ in .easeInOut(duration: 0.85) }
            .frame(width: 18, height: 18)
            .animation(.easeInOut(duration: 0.35), value: dot)
            .animation(.easeInOut(duration: 0.35), value: waiting)
    }

    private var ring: some View {
        ZStack {
            Annulus(t: dot ? 1 : 0)
                .fill(dot ? Color.finishedDot : Color.white.opacity(0.18), style: FillStyle(eoFill: true))
            ArcSpinner(color: waiting ? NSColor.needsYou : .white, lineWidth: 1.6, period: 1.1)
                .frame(width: 18, height: 18)
                .opacity(dot ? 0 : 1)
                .scaleEffect(dot ? 0.3 : 1)
            Text("\(shown)")
                .font(.system(size: shown > 9 ? 8 : 9.5, weight: .bold).monospacedDigit())
                .foregroundStyle(waiting ? Color.needsYou : Color.white)
                .contentTransition(.numericText())
                .opacity(dot ? 0 : 1)
                .scaleEffect(dot ? 0.3 : 1)
        }
        .frame(width: 18, height: 18)
        .animation(.spring(response: 0.5, dampingFraction: 0.72), value: dot)
        .onAppear { if count > 0 { shown = count } }
        .onChange(of: count) { _, c in if c > 0 { withAnimation(.spring(duration: 0.3)) { shown = c } } }
    }
}

/// A ring (t = 0, 18 pt) that becomes a small filled dot (t = 1, 6 pt).
struct Annulus: Shape {
    var t: CGFloat
    var animatableData: CGFloat { get { t } set { t = newValue } }

    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let outer = max(0.5, 9 + (3 - 9) * t)
        let inner = max(0, 7.4 * (1 - t * 1.3))
        var p = Path()
        p.addEllipse(in: CGRect(x: c.x - outer, y: c.y - outer, width: outer * 2, height: outer * 2))
        if inner > 0.05 {
            p.addEllipse(in: CGRect(x: c.x - inner, y: c.y - inner, width: inner * 2, height: inner * 2))
        }
        return p
    }
}

/// Spinning ring with the number of running chats inside.
struct RingCount: View {
    let count: Int
    var waiting = false

    var body: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.18), lineWidth: 1.6)
            ArcSpinner(color: waiting ? NSColor.needsYou : .white, lineWidth: 1.6, period: 1.1)
            Text("\(count)")
                .font(.system(size: count > 9 ? 8 : 9.5, weight: .bold).monospacedDigit())
                .foregroundStyle(waiting ? Color.needsYou : Color.white)
                .contentTransition(.numericText())
        }
        .frame(width: 18, height: 18)
    }
}

/// "Working" in the chat lists: the spinner, or the pulsing dot when that's the chosen look.
struct RunningIndicator: View {
    @ObservedObject var store = RunStore.shared
    var size: CGFloat = 12
    var body: some View {
        if store.pulseWhileRunning {
            TimelineView(.animation(minimumInterval: 1 / 30)) { t in
                let phase = t.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.7) / 1.7
                let o = 0.28 + 0.72 * (0.5 + 0.5 * cos(phase * 2 * .pi))      // 1 → 0.28 → 1, eased
                Circle().fill(Color.white.opacity(o))
                    .frame(width: 6, height: 6)
            }
            .frame(width: size, height: size)
        } else {
            SpinnerRing(size: size)
        }
    }
}

/// Small spinner without a number (rows, status lines).
struct SpinnerRing: View {
    var color: Color = .white
    var size: CGFloat = 12

    var body: some View {
        ZStack {
            Circle().stroke(color.opacity(0.2), lineWidth: 1.5)
            ArcSpinner(color: NSColor(color), lineWidth: 1.5, period: 1.0)
        }
        .frame(width: size, height: size)
    }
}

/// The rotating arc, driven by Core Animation on the render server: it keeps a steady
/// spin no matter what SwiftUI animations run around it, and costs almost nothing.
struct ArcSpinner: NSViewRepresentable {
    var color: NSColor
    var lineWidth: CGFloat
    var period: CFTimeInterval

    final class SpinnerView: NSView {
        let arc = CAShapeLayer()
        var period: CFTimeInterval = 1

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.addSublayer(arc)
            arc.fillColor = nil
            arc.lineCap = .round
            arc.strokeStart = 0
            arc.strokeEnd = 0.3
        }
        required init?(coder: NSCoder) { fatalError() }

        override func layout() {
            super.layout()
            CATransaction.begin(); CATransaction.setDisableActions(true)
            arc.frame = bounds
            let inset = arc.lineWidth / 2
            arc.path = CGPath(ellipseIn: bounds.insetBy(dx: inset, dy: inset), transform: nil)
            CATransaction.commit()
            spin()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            spin()
        }

        func spin() {
            guard window != nil else { return }
            if arc.animation(forKey: "spin") != nil { return }
            let a = CABasicAnimation(keyPath: "transform.rotation.z")
            a.fromValue = 0
            a.toValue = -2 * Double.pi            // clockwise on screen
            a.duration = period
            a.repeatCount = .infinity
            a.isRemovedOnCompletion = false
            arc.add(a, forKey: "spin")
        }
    }

    func makeNSView(context: Context) -> SpinnerView {
        let v = SpinnerView(frame: .zero)
        v.period = period
        return v
    }

    func updateNSView(_ v: SpinnerView, context: Context) {
        v.arc.strokeColor = color.cgColor
        v.arc.lineWidth = lineWidth
        if v.period != period { v.period = period; v.arc.removeAnimation(forKey: "spin"); v.spin() }
    }
}

// MARK: - Alert

struct AlertView: View {
    let alert: AlertInfo
    let geo: NotchGeometry
    @State private var hover = false

    var body: some View {
        let r = alert.run
        VStack(spacing: 0) {
            Color.clear.frame(height: geo.notch.height)
            HStack(spacing: 8) {
                ZStack {
                    Circle().fill(tint.gradient).frame(width: 18, height: 18)
                    Image(systemName: icon)
                        .font(.system(size: 8.5, weight: .heavy))
                        .foregroundStyle(.white)
                }
                Text(r.headline)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .layoutPriority(1)
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.45))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.white.opacity(hover ? 0.8 : 0.3))
            }
            .padding(.horizontal, 18)
            .frame(maxHeight: .infinity)
        }
        .contentShape(Rectangle())
        .onTapGesture { NotchController.shared.alertTapped(alert) }
        .onHover { h in hover = h; NotchController.shared.alertHover(h) }
        .help("Open this chat")
    }

    private var detail: String {
        switch alert.kind {
        case .finished: return alert.run.isQuickChat ? "answered" : alert.run.subline
        case .waiting: return "needs your OK"
        case .failed: return "stopped with an error"
        }
    }
    private var tint: Color {
        switch alert.kind { case .finished: return .green; case .waiting: return .needsYou; case .failed: return .red }
    }
    private var icon: String {
        switch alert.kind { case .finished: return "checkmark"; case .waiting: return "ellipsis.bubble.fill"; case .failed: return "exclamationmark" }
    }
}

// MARK: - Expanded panel

private struct PanelHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct PanelView: View {
    let model: NotchModel                    // not observed: see ComposerFocus
    @ObservedObject var crash = CrashReporter.shared
    @ObservedObject var store = RunStore.shared
    @ObservedObject var chat = QuickChat.shared
    @ObservedObject var search = ChatSearch.shared
    let geo: NotchGeometry
    @State private var hooksInstalled = HookInstaller.isInstalled
    @State private var setupError: String?

    /// The chats in the list. Your last message from here shows as an ordinary row (in place of
    /// the chat it went to) while it's being answered and until you've seen the answer.
    private var otherRuns: [Run] {
        var list = (store.running + store.finished).filter { !$0.isQuickChat }
        if let r = chat.reply, r.state == .running || !r.seen {
            list.removeAll { $0.id == r.id }
            list.insert(r, at: 0)
        }
        return list
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            topBand
            if search.isOpen {
                ChatSearchView()
                    .transition(.opacity)
            } else {
                if crash.pending != nil { crashBanner }
                if !hooksInstalled { setupBanner }
                if !otherRuns.isEmpty { RunsList(runs: otherRuns) }
            }
            // kept alive (it holds the keyboard focus that makes opening instant), just folded away
            Composer(model: model, inPanel: true)
                .opacity(search.isOpen ? 0 : 1)
                .frame(height: search.isOpen ? 0 : nil, alignment: .top)
                .clipped()
                .allowsHitTesting(!search.isOpen)
            if otherRuns.isEmpty && !chat.hasConversation && !search.isOpen {
                Text("⌥Space  ·  ⌘K find a chat  ·  ⌘N new chat  ·  esc")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.2))
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, PanelView.side)
        .padding(.bottom, 18)
        .fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { p in Color.clear.preference(key: PanelHeightKey.self, value: p.size.height) })
        .onPreferenceChange(PanelHeightKey.self) { h in
            if h > 0, abs(model.panelHeight - h) > 0.5 { model.panelHeight = h }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(DragSurface())
    }

    /// Inner margin: the ear (12) plus breathing room, so nothing sits on the curved sides.
    static let side: CGFloat = 30

    /// The row level with the notch / menu bar: clicking it closes the panel again
    /// (the same spot that opened it). The menu sits at the right.
    private var topBand: some View {
        HStack(spacing: 0) {
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture { NotchController.shared.collapse() }
                .notchDrag()
            SettingsMenu(hooksInstalled: $hooksInstalled)
        }
        .frame(height: geo.notch.height)
        .padding(.horizontal, -PanelView.side)          // reach the panel's edges
        .padding(.trailing, 24)
    }

    /// After a crash (the app restarted itself): offer to send the details.
    private var crashBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 15)).foregroundStyle(Color.needsYou)
            VStack(alignment: .leading, spacing: 1) {
                Text("Notcha crashed and restarted").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.white)
                Text("Send the details so it can be fixed. Opens a GitHub issue; nothing is sent without you.")
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.5)).lineLimit(2)
            }
            Spacer()
            Button("Report") { crash.report() }.buttonStyle(PillButtonStyle())
            Button { crash.dismiss() } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white.opacity(0.5))
                    .frame(width: 20, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("Dismiss")
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.07)))
    }

    private var setupBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "bolt.horizontal.circle.fill").font(.system(size: 16)).foregroundStyle(.white.opacity(0.8))
            VStack(alignment: .leading, spacing: 1) {
                Text("Connect to Claude Code").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.white)
                Text(setupError ?? "Adds small hooks so your chats show up here.")
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.5)).lineLimit(2)
            }
            Spacer()
            Button("Connect") {
                do { try HookInstaller.install(); hooksInstalled = HookInstaller.isInstalled }
                catch { setupError = error.localizedDescription }
            }
            .buttonStyle(PillButtonStyle())
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.07)))
    }
}

struct PillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.black)
            .padding(.horizontal, 12).padding(.vertical, 5)
            .background(Capsule().fill(Color.white.opacity(configuration.isPressed ? 0.7 : 0.92)))
    }
}

struct SettingsMenu: View {
    @ObservedObject var store = RunStore.shared
    @Binding var hooksInstalled: Bool
    @State private var login = LoginItem.isOn

    var body: some View {
        Menu {
            Picker("When a Chat Finishes", selection: $store.subtleFinish) {
                Text("Show a Banner").tag(false)
                Text("Just a Dot").tag(true)
            }
            .pickerStyle(.inline)
            Divider()
            Picker("While Working", selection: $store.pulseWhileRunning) {
                Text("Spinning Ring").tag(false)
                Text("Pulsing Dot").tag(true)
            }
            .pickerStyle(.inline)
            Divider()
            Toggle("Sound", isOn: $store.soundEnabled)
            Toggle("Open at Login", isOn: Binding(get: { login }, set: { LoginItem.set($0); login = LoginItem.isOn }))
            Divider()
            Text("Open with ⌥Space · Tab switches chats")
            if !hooksInstalled {
                Button("Connect to Claude Code") { try? HookInstaller.install(); hooksInstalled = HookInstaller.isInstalled }
            }
            Divider()
            Button("Quit Notcha") { NSApp.terminate(nil) }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.6))
                .frame(width: 26, height: 20)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onAppear { login = LoginItem.isOn }
    }
}

// MARK: runs

struct RunsList: View {
    let runs: [Run]
    var body: some View {
        VStack(spacing: 2) {
            ForEach(runs.prefix(5)) { RunRow(run: $0) }
            if runs.count > 5 {
                Text("+\(runs.count - 5) more")
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.4))
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 36)
            }
        }
    }
}

struct RunRow: View {
    let run: Run
    @ObservedObject var chat = QuickChat.shared
    @State private var hover = false
    @State private var replyHover = false        // the ↩ button itself, not the whole row

    private var selected: Bool { chat.target?.id == run.id }

    var body: some View {
        HStack(spacing: 6) {
            Button {
                NotchController.shared.collapse()
                RunStore.shared.markSeen(run)
                if chat.reply?.id == run.id { chat.replySeen() }
                RunStore.shared.open(run)                          // the chat itself, in Claude
            } label: {
                HStack(spacing: 11) {
                    indicator.frame(width: 18, height: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(run.headline).font(.system(size: 13, weight: .medium)).foregroundStyle(.white).lineLimit(1)
                        Text(run.subline).font(.system(size: 11)).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    if let note = sentNote {
                        Label(note, systemImage: "checkmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.75))
                            .transition(.opacity)
                    } else {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            Text(trailing)
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.4))
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open this chat")

            // talk to this chat from the box below (Claude Code and Codex chats)
            if run.canReply {
            // talk to this chat from the box below
            Button {
                withAnimation(.spring(duration: 0.25)) {
                    if selected { chat.clearTarget() } else { chat.select(run) }
                }
                NotchController.shared.focusComposer()
            } label: {
                ZStack {
                    Circle().fill(Color.white.opacity(selected ? 0.95 : (replyHover ? 0.14 : 0.0)))
                    Image(systemName: "arrowshape.turn.up.left.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(selected ? Color.black : Color.white.opacity(replyHover ? 0.85 : (hover ? 0.5 : 0.3)))
                }
                .frame(width: 24, height: 24)
                .contentShape(Circle())
                .onHover { replyHover = $0 }
                .animation(.easeOut(duration: 0.12), value: replyHover)
            }
            .buttonStyle(.plain)
            .help(selected ? "Stop replying to this chat" : "Reply to this chat from here")
            }
        }
        .padding(.leading, 8).padding(.trailing, 4).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.white.opacity(selected ? 0.1 : (hover ? 0.06 : 0))))
        .onHover { hover = $0 }
    }

    /// Feedback on the row your message went to: "Sent", or how many wait for Claude to finish.
    private var sentNote: String? {
        guard chat.reply?.id == run.id else { return nil }
        if chat.queuedCount > 0 { return chat.queuedCount == 1 ? "Sent · next up" : "\(chat.queuedCount) waiting" }
        return chat.justSent ? "Sent" : nil
    }

    private var trailing: String {
        switch run.state {
        case .finished: return run.finishedAt.map(formatAgo) ?? ""
        case .waiting: return run.needsYou ? "needs you" : formatDuration(run.duration)
        default: return formatDuration(run.duration)
        }
    }

    @ViewBuilder private var indicator: some View {
        switch run.state {
        case .running: RunningIndicator(size: 13)
        case .waiting where run.needsYou: Image(systemName: "ellipsis.bubble.fill").font(.system(size: 12)).foregroundStyle(Color.needsYou)
        case .waiting: SpinnerRing(size: 13)
        default:
            if run.failed {
                Image(systemName: "exclamationmark.circle.fill").font(.system(size: 14)).foregroundStyle(.red)
            } else if run.seen {
                Image(systemName: "checkmark").font(.system(size: 10.5, weight: .bold)).foregroundStyle(.white.opacity(0.35))
            } else {
                Circle().fill(Color.finishedDot).frame(width: 7, height: 7)
            }
        }
    }
}

// MARK: conversation

struct ConversationView: View {
    @ObservedObject var chat = QuickChat.shared
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(chat.items) { item in bubble(item) }
                        if let s = chat.status {
                            HStack(spacing: 7) {
                                SpinnerRing(size: 11)
                                Text(s).font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.5))
                            }
                            .id("status")
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .background(GeometryReader { p in
                        Color.clear.onAppear { contentHeight = p.size.height }
                            .onChange(of: p.size.height) { _, h in contentHeight = h }
                    })
                }
                .frame(height: min(max(contentHeight, 20), 300))
                .onChange(of: chat.items) { _, _ in withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("end") } }
                .onChange(of: chat.status) { _, _ in proxy.scrollTo("end") }
            }
            HStack(spacing: 14) {
                Button("New chat") { chat.startNewChat() }
                if chat.sessionId != nil && !chat.isRunning {
                    Button("Continue in Terminal") { chat.continueInTerminal() }
                }
                Spacer()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.white.opacity(0.45))
        }
    }

    @ViewBuilder private func bubble(_ item: ChatItem) -> some View {
        switch item.kind {
        case .user:
            if !item.images.isEmpty {
                HStack { Spacer(minLength: 60); SentImages(images: item.images) }
            }
            if !item.text.isEmpty {
                HStack {
                    Spacer(minLength: 60)
                    Text(item.text)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.1)))
                        .textSelection(.enabled)
                }
            }
        case .assistant:
            Text(Self.markdown(item.text))
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.92))
                .lineSpacing(2)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .note:
            Text(item.text)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.4))
                .frame(maxWidth: .infinity, alignment: .leading)
        case .error:
            Text(item.text)
                .font(.system(size: 12))
                .foregroundStyle(Color(nsColor: .systemRed).opacity(0.9))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private static let mdCache: NSCache<NSString, MDBox> = { let c = NSCache<NSString, MDBox>(); c.countLimit = 300; return c }()
    final class MDBox { let v: AttributedString; init(_ v: AttributedString) { self.v = v } }

    /// Parsed once per text: parsing on every frame of an animation made the big chat stutter.
    static func markdown(_ s: String) -> AttributedString {
        if let hit = mdCache.object(forKey: s as NSString) { return hit.v }
        let v = parseMarkdown(s)
        mdCache.setObject(MDBox(v), forKey: s as NSString)
        return v
    }

    private static func parseMarkdown(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(s)
    }
}

// MARK: composer

struct Composer: View {
    let model: NotchModel                    // not observed: see ComposerFocus
    /// Which one this is: the small panel's or the big chat's. Only the visible one takes the
    /// keyboard; asked at focus time, so switching views doesn't rebuild anything.
    var inPanel = false
    @ObservedObject private var focus = ComposerFocus.shared
    @Environment(\.composerSpace) private var space
    @ObservedObject var chat = QuickChat.shared
    @ObservedObject var store = RunStore.shared
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            context
            if let n = chat.notice { notice(n) }
            VStack(alignment: .leading, spacing: 5) {
                if !chat.attachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(chat.attachments) { a in
                                AttachmentThumb(attachment: a)
                                    .transition(.scale(scale: 0.5, anchor: .bottomLeading).combined(with: .opacity))
                            }
                        }
                        .padding(.top, 9).padding(.bottom, 3).padding(.leading, 8).padding(.trailing, 6)   // room to grow on hover
                    }
                }
                HStack(alignment: .center, spacing: 8) {
                    field
                    sendButton
                }
                .padding(.leading, 14).padding(.trailing, 6).padding(.vertical, 6)
                .frame(minHeight: 38)
            }
            .background(RoundedRectangle(cornerRadius: chat.attachments.isEmpty ? 19 : 16, style: .continuous)
                .fill(Color.white.opacity(0.09)))
            .animation(.spring(response: 0.32, dampingFraction: 0.78), value: chat.attachments)
        }

        .onChange(of: focus.token) { _, _ in
            let state = NotchController.shared.currentMode
            guard inPanel ? state == .expanded : state == .full else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { if !focused { focused = true } }
        }
        .onAppear {
            if chat.folder == FileManager.default.homeDirectoryForCurrentUser.path, let f = store.recentFolders.first {
                chat.folder = f
            }
            // built once (hidden) at launch: take focus now, so opening never has to
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { focused = true }
        }
    }

    /// The text box. It grows with your text up to ~8 lines, then scrolls. The scrolling is
    /// done by a scroll view around it: a text field that scrolls itself draws its text twice,
    /// one copy over the other, once the text is longer than the box.
    @State private var fieldHeight: CGFloat = 18
    private static let maxFieldHeight: CGFloat = 140

    private var field: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: fieldHeight > Self.maxFieldHeight) {
                TextField(placeholder, text: $chat.draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5))
                    .foregroundStyle(.white)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .focused($focused)
                    .onSubmit { chat.send() }
                    .background(GeometryReader { p in
                        Color.clear.preference(key: FieldHeightKey.self, value: p.size.height)
                    })
                Color.clear.frame(height: 0).id("end")
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(max(fieldHeight, 17), Self.maxFieldHeight))
            .onPreferenceChange(FieldHeightKey.self) { h in
                if abs(h - fieldHeight) > 0.5 { fieldHeight = h }
            }
            .onChange(of: chat.draft) { old, new in
                // typing or dictating at the end: keep the newest line in view
                if fieldHeight > Self.maxFieldHeight, new.count > old.count, new.hasPrefix(old) {
                    proxy.scrollTo("end", anchor: .bottom)
                }
            }
        }
    }

    /// One quiet control that says where the message goes, and lets you change it.
    private var context: some View {
        HStack(spacing: 0) {
            TargetMenu()
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 6)
    }

    private func notice(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "camera.viewfinder").font(.system(size: 11, weight: .semibold))
            Text(text).font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if text.contains("Screen Recording") {
                Button("Open Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                }
                .buttonStyle(.plain).font(.system(size: 11, weight: .semibold)).foregroundStyle(.white.opacity(0.85))
            }
            Button { chat.notice = nil } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                .buttonStyle(.plain)
        }
        .foregroundStyle(.white.opacity(0.55))
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.06)))
    }

    private var placeholder: String {
        if !chat.attachments.isEmpty && chat.draft.isEmpty { return "Say what to look at…" }
        if chat.hasConversation { return "Reply…" }
        return chat.target != nil ? "Message this chat…" : "Ask \(chat.agent.name)…"
    }

    @ViewBuilder private var sendButton: some View {
        let empty = !chat.canSend
        let stopping = chat.isRunning && empty           // a typed message is sent even while it works
        Button {
            stopping ? chat.stop() : chat.send()
        } label: {
            ZStack {
                Circle().fill(Color.white.opacity(chat.isRunning || !empty ? 0.95 : 0.12))
                Image(systemName: chat.justSent ? "checkmark" : stopping ? "stop.fill" : "arrow.up")
                    .font(.system(size: chat.justSent ? 11 : stopping ? 9 : 12, weight: .bold))
                    .contentTransition(.symbolEffect(.replace))
                    .animation(.easeOut(duration: 0.15), value: chat.justSent)
                    .foregroundStyle(chat.isRunning || !empty ? Color.black : Color.white.opacity(0.4))
            }
            .frame(width: 26, height: 26)
        }
        .buttonStyle(.plain)
        .disabled(!chat.isRunning && empty)
        .help(stopping ? "Stop" : "Send (Return)")
    }
}

/// "Talking to …": continue one of your recent chats, or start a new one in a project.
/// The chat box is the same in the panel and the big chat: when one becomes the other, it
/// slides from its old spot to its new one instead of fading out and back in.
private struct GlideBetweenViews: ViewModifier {
    let space: Namespace.ID?
    func body(content: Content) -> some View {
        if let space { content.matchedGeometryEffect(id: "composer", in: space) } else { content }
    }
}

/// A screenshot waiting in the chat box: click to look at it, × to remove it.
struct AttachmentThumb: View {
    let attachment: Attachment
    @ObservedObject var chat = QuickChat.shared
    @State private var hover = false
    @State private var instance = UUID()       // panel and big chat can both show it for a moment

    var body: some View {
        let s = attachment.pixelSize
        let h: CGFloat = 44
        let w = min(96, max(32, h * s.width / max(s.height, 1)))
        ZStack(alignment: .topTrailing) {
            // only the picture grows on hover; the hover/click area below stays put, so its edge
            // never moves under the cursor (that made it flicker in and out)
            Image(nsImage: attachment.thumb)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: w, height: h)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
                .scaleEffect(hover ? 1.03 : 1)
                .animation(.spring(response: 0.25, dampingFraction: 0.8), value: hover)
                .contentShape(Rectangle())
                .onTapGesture { PreviewController.shared.show(attachment) }
                .help("Click to view and draw on it")
            Button { withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { chat.removeAttachment(attachment) } } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 7.5, weight: .heavy))
                    .foregroundStyle(.black)
                    .frame(width: 16, height: 16)
                    .background(Circle().fill(Color.white.opacity(0.92)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .offset(x: 5, y: -5)
            .opacity(hover ? 1 : 0)
            .help("Remove")
        }
        .frame(width: w, height: h)
        .contentShape(Rectangle().inset(by: -6))        // includes the × corner, so it doesn't vanish under you
        .onHover { hover = $0 }
        .background(GeometryReader { p in
            let f = p.frame(in: .global)
            Color.clear
                .onAppear { ThumbCursor.set(instance, f) }
                .onChange(of: f) { _, nf in ThumbCursor.set(instance, nf) }
        })
        .onDisappear { ThumbCursor.remove(instance) }
    }
}

/// Where the thumbnails are (window coordinates, top-left origin), so the notch window can show
/// the magnifier over a picture and the arrow over its ×, decided fresh on every mouse move.
enum ThumbCursor {
    private static var tiles: [UUID: CGRect] = [:]
    static func set(_ id: UUID, _ r: CGRect) { tiles[id] = r }
    static func remove(_ id: UUID) { tiles[id] = nil }

    /// The cursor for this point, or nil when it isn't over a thumbnail.
    static func cursor(at p: CGPoint) -> NSCursor? {
        for r in tiles.values {
            let x = CGRect(x: r.maxX - 11, y: r.minY - 5, width: 16, height: 16).insetBy(dx: -2, dy: -2)  // the ×
            if x.contains(p) { return .arrow }
            if r.contains(p) { return .zoomIn }
        }
        return nil
    }
}



/// Pictures you sent, shown small in your message.
struct SentImages: View {
    let images: [NSImage]
    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(images.enumerated()), id: \.offset) { _, img in
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: min(140, 70 * img.size.width / max(img.size.height, 1)), height: 70)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }
}

struct TargetMenu: View {
    @ObservedObject var chat = QuickChat.shared
    @ObservedObject var store = RunStore.shared

    var body: some View {
        Menu {
            let chats = store.recentChats.prefix(8)
            if !chats.isEmpty {
                Section("Continue a chat") {
                    ForEach(Array(chats)) { r in
                        Button { chat.choose(r); NotchController.shared.focusComposer() } label: {
                            let name = Self.short(r.headline, max: 60) + (r.isCodex ? "  · Codex" : "")
                            if chat.target?.id == r.id { Label(name, systemImage: "checkmark") }
                            else { Text(name) }
                        }
                    }
                }
            }
            Section("New chats go to") {
                ForEach(Agent.allCases, id: \.self) { a in
                    Button { chat.startNewChat(with: a); NotchController.shared.focusComposer() } label: {
                        if chat.newChatAgent == a { Label(a.name, systemImage: "checkmark") } else { Text(a.name) }
                    }
                }
            }
            Section("New \(chat.newChatAgent.name) chat in") {
                ForEach(Array(folders.prefix(12)), id: \.self) { f in
                    Button { chat.startNewChat(in: f); NotchController.shared.focusComposer() } label: {
                        if chat.target == nil && !chat.hasConversation && f == chat.folder {
                            Label(name(f), systemImage: "checkmark")
                        } else {
                            Text(name(f))
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: chat.target != nil ? "arrowshape.turn.up.left.fill" : "plus.bubble.fill")
                    .font(.system(size: 9))
                Text(label)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold))
            }
            .foregroundStyle(.white.opacity(0.45))
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(chat.isRunning)
        .help("Who you're talking to")
    }

    private var label: String {
        if let t = chat.target { return Self.short(t.headline) + (t.isCodex ? " · Codex" : "") }
        return (chat.hasConversation ? "\(chat.agent.name) · " : "New \(chat.agent.name) chat · ") + chat.folderName
    }

    /// Long chat titles would push the panel's content past its edges: keep it to one short line.
    static func short(_ s: String, max: Int = 46) -> String {
        let one = s.replacingOccurrences(of: "\n", with: " ")
        return one.count > max ? String(one.prefix(max - 1)).trimmingCharacters(in: .whitespaces) + "…" : one
    }

    private var folders: [String] {
        ([chat.folder] + store.allRecentFolders).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
    }

    private func name(_ path: String) -> String {
        path == FileManager.default.homeDirectoryForCurrentUser.path ? "Home" : (path as NSString).lastPathComponent
    }
}

// MARK: - Full-screen detection

/// Asks the Window Server whether a display currently shows a full-screen Space (type 4).
/// Looked up at runtime, so a missing symbol simply reads as "not full screen".
enum FullScreenSpaces {
    private typealias MainConn = @convention(c) () -> Int32
    private typealias CopySpaces = @convention(c) (Int32) -> Unmanaged<CFArray>?
    private static let handle = dlopen(nil, RTLD_NOW)
    private static let conn: MainConn? = dlsym(handle, "CGSMainConnectionID").map { unsafeBitCast($0, to: MainConn.self) }
    private static let copy: CopySpaces? = dlsym(handle, "CGSCopyManagedDisplaySpaces").map { unsafeBitCast($0, to: CopySpaces.self) }

    static func isFullScreen(_ screen: NSScreen) -> Bool {
        guard let conn, let copy, let arr = copy(conn())?.takeRetainedValue() as? [[String: Any]] else { return false }
        let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) ?? 0
        let uuid = CGDisplayCreateUUIDFromDisplayID(id).map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String }
        for d in arr {
            guard let cur = d["Current Space"] as? [String: Any], (cur["type"] as? Int) == 4,
                  let did = d["Display Identifier"] as? String else { continue }
            if did == uuid || (did == "Main" && CGDisplayIsMain(id) != 0) { return true }
        }
        return false
    }
}

// MARK: - Global shortcut (⌃⌥Space)

final class HotKey {
    private var ref: EventHotKeyRef?
    private static var handlers: [UInt32: () -> Void] = [:]
    private static var installed = false

    init(id: UInt32, keyCode: UInt32, modifiers: UInt32, handler: @escaping () -> Void) {
        Self.handlers[id] = handler
        Self.installHandler()
        let hk = EventHotKeyID(signature: OSType(0x434C_5255), id: id)   // 'CLRU'
        RegisterEventHotKey(keyCode, modifiers, hk, GetApplicationEventTarget(), 0, &ref)
    }

    private static func installHandler() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            DispatchQueue.main.async { HotKey.handlers[hk.id]?() }
            return noErr
        }, 1, &spec, nil, nil)
    }
}

/// Tap ⌥⌘ on their own (press both, let go, no other key in between) to open or close.
/// Reads the keyboard's modifier state, which needs no special permission: no key logging.
final class ModifierChord {
    private var timer: Timer?
    private var downAt: CFTimeInterval?      // when ⌥⌘ were both held (and nothing else)
    private var spoiled = false              // another modifier or key joined in
    private let handler: () -> Void

    init(handler: @escaping () -> Void) {
        self.handler = handler
        let t = Timer(timeInterval: 1.0 / 40, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = 0.005
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        let f = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let mods = f.intersection([.command, .option, .control, .shift, .function])
        let now = CACurrentMediaTime()
        if mods == [.command, .option] {
            if downAt == nil { downAt = now; spoiled = false }
            // a real key pressed while holding (⌥⌘V, ⌥⌘Esc…) means it was a shortcut, not a tap
            if let d = downAt, CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) < now - d {
                spoiled = true
            }
            return
        }
        if let d = downAt {
            if mods.isEmpty {
                let held = now - d
                let since = { (t: CGEventType) in CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: t) }
                // a key, click or scroll while holding (⌥⌘-click, ⌥⌘V…) means it was used as a modifier
                let keyed = min(since(.keyDown), since(.leftMouseDown), since(.rightMouseDown), since(.scrollWheel)) < held + 0.05
                if !spoiled && !keyed && held < 0.6 { handler() }
                downAt = nil
            } else if !mods.isSubset(of: [.command, .option]) {
                spoiled = true                // e.g. ⇧ added: someone's typing a shortcut
            }
            // one of the two still held: wait for the full release
        }
    }
}

/// macOS only lets the frontmost app change the cursor. The notch never takes focus, so this
/// asks the window server to accept our cursor anyway (the same switch other menu-bar tools use).
enum BackgroundCursor {
    private typealias MainConn = @convention(c) () -> Int32
    private typealias SetProp = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32

    static func enable() {
        guard let h = dlopen(nil, RTLD_LAZY),
              let c = dlsym(h, "_CGSDefaultConnection") ?? dlsym(h, "CGSMainConnectionID"),
              let s = dlsym(h, "CGSSetConnectionProperty") else { return }
        let conn = unsafeBitCast(c, to: MainConn.self)()
        _ = unsafeBitCast(s, to: SetProp.self)(conn, conn, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var hotKey: HotKey?
    private var chord: ModifierChord?
    private var altSpace: HotKey?

    func applicationDidFinishLaunching(_ n: Notification) {
        if let i = CommandLine.arguments.firstIndex(of: "--health-shot"), i + 1 < CommandLine.arguments.count {
            HealthDebug.shot(to: CommandLine.arguments[i + 1])     // renders the Mac Health pages to PNGs, then quits
            return
        }
        // run under launchd so a crash restarts us; this copy steps aside for the supervised one
        if Watchdog.handOff() { exit(0) }
        if Watchdog.inCrashLoop() { Watchdog.markCleanExit(); exit(0) }

        // one instance: a newly launched copy replaces an older one
        let me = ProcessInfo.processInfo.processIdentifier
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: ownBundleID)
        where app.processIdentifier != me {
            app.terminate()
        }

        RunStore.shared.start()
        NotchController.shared.start()
        hotKey = HotKey(id: 1, keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | optionKey)) {
            NotchController.shared.toggle()
        }
        chord = ModifierChord { SnapController.shared.suppressOption(); NotchController.shared.toggle() }
        // ⌥Space too (free once Claude's own quick-entry shortcut is turned off)
        altSpace = HotKey(id: 2, keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey)) {
            SnapController.shared.suppressOption()          // ⌥ is still down: that's not a screenshot
            NotchController.shared.toggle()
        }
        BackgroundCursor.enable()
        HealthMenu.shared.install()      // Mac Health, top right of the menu bar
        // keep the installed hook script in step with the app's bundled copy
        if HookInstaller.isInstalled, let bundled = Bundle.main.url(forResource: "hook", withExtension: "sh"),
           let a = try? Data(contentsOf: bundled), let b = try? Data(contentsOf: HookInstaller.hookURL), a != b {
            try? HookInstaller.install()
        }
        // Codex and Cursor too, once Claude Code is connected (adds itself if they appear later)
        if HookInstaller.isInstalled { HookInstaller.installOthers() }
        if CommandLine.arguments.contains("--demo-alert") {
            var r = Run(id: "demo-alert")
            r.title = "Fix the timeline scrubbing jitter"
            r.cwd = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Developer/film-board").path
            r.state = .finished
            r.startedAt = Date().addingTimeInterval(-134)
            r.finishedAt = Date()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                NotchController.shared.showAlert(AlertInfo(run: r, kind: .finished))
            }
        }
        DebugHooks.install()
        CrashReporter.shared.check()
        if Watchdog.crashedLastTime && CrashReporter.shared.pending == nil {
            // macOS writes the crash report a few seconds after the crash: look again
            for delay in [3.0, 8.0, 20.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    guard CrashReporter.shared.pending == nil else { return }
                    CrashReporter.shared.check()
                    if CrashReporter.shared.pending != nil { NotchController.shared.expand() }
                }
            }
        }
        if !HookInstaller.isInstalled || CommandLine.arguments.contains("--open") || CrashReporter.shared.pending != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { NotchController.shared.expand() }
        }
    }

    func applicationWillTerminate(_ n: Notification) {
        Watchdog.markCleanExit()               // a normal quit: launchd leaves it quit
    }
}

@main
struct ClaudeRunsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        Settings { EmptyView() }
    }
}

func dlog(_ s: String) {
    if ProcessInfo.processInfo.environment["NOTCHA_DEBUG"] != nil || ProcessInfo.processInfo.environment["CLAUDE_RUNS_DEBUG"] != nil { FileHandle.standardError.write(("[runs] " + s + "\n").data(using: .utf8)!) }
}

// MARK: - Colors

extension NSColor {
    /// "Needs you": a warm amber, like Claude's own "Awaiting input" tag. Not an alarm.
    static let needsYou = NSColor(srgbRed: 0.93, green: 0.66, blue: 0.26, alpha: 1)
}
extension Color {
    static let needsYou = Color(nsColor: .needsYou)
    /// "Ready": the same blue as the unread dot in the Claude app.
    static let finishedDot = Color(nsColor: .systemBlue)
}

/// Height of the composer's text (see Composer.field).
struct FieldHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
