import AppKit
import Observation

/// One thing the pet is holding out for you: a turn that finished while you were elsewhere, a
/// note the model sent, or a session waiting on a permission answer.
struct PetPad: Identifiable, Equatable, Sendable {
    enum Kind: Sendable { case finished, note, permission }

    let id: String
    var kind: Kind
    var title: String
    var detail: String?
    /// Where clicking the pad goes (`Library.reveal`).
    var session: String?
    var row: String?
    /// A permission pad that a plain Allow can answer from the pet. A Customize proposal
    /// can't (`Notifier.offersAllow`): its pad only opens the card.
    var decides = false
    /// When it arrived: news you ignore fades (`PetBrain.expire`).
    var at = Date.now
}

/// The pet's state, as plain values: what it holds and whether it is awake. No AppKit, so the
/// rules are testable without a window.
struct PetBrain: Equatable {
    /// More than this and the oldest finished pad goes first: the pet is a glance, not an inbox.
    static let capacity = 4
    /// How close the pointer comes before the pet wakes, in points from its edge.
    static let wakeRadius: CGFloat = 90
    /// How long the pointer rests on the pet before it opens up: a trip to the menus passes
    /// straight over it.
    static let dwell: TimeInterval = 0.35
    /// How long ignored news stays up. A note is the model asking for a look, so it gets a few
    /// minutes; a finished turn waits longer, and goes anyway when frog comes forward. A
    /// permission request never fades: that session is stopped until it's answered.
    static let noteLife: TimeInterval = 5 * 60
    static let finishedLife: TimeInterval = 30 * 60

    private(set) var pads: [PetPad] = []
    var near = false

    /// Asleep only with nothing to show and nobody near.
    var awake: Bool { near || !pads.isEmpty }

    /// Newest first. A pad with a known id replaces itself in place (a session that finishes
    /// twice while you're away is one pad, not two).
    mutating func add(_ pad: PetPad) {
        if let i = pads.firstIndex(where: { $0.id == pad.id }) {
            pads[i] = pad
            return
        }
        pads.insert(pad, at: 0)
        while pads.count > Self.capacity {
            // Blocked work outlives news: drop the oldest finished pad, then the oldest note,
            // and a permission request only when nothing else is left.
            let victim = pads.lastIndex { $0.kind == .finished }
                ?? pads.lastIndex { $0.kind == .note }
                ?? pads.count - 1
            pads.remove(at: victim)
        }
    }

    mutating func remove(_ id: String) {
        pads.removeAll { $0.id == id }
    }

    /// frog came forward: what finished while you were away has been looked at. Notes and
    /// permission requests stay until they're clicked or answered.
    mutating func cameForward() {
        pads.removeAll { $0.kind == .finished }
    }

    /// Drop the news that has been ignored long enough. True when something went.
    @discardableResult
    mutating func expire(now: Date = .now) -> Bool {
        let before = pads.count
        pads.removeAll { pad in
            switch pad.kind {
            case .note: now.timeIntervalSince(pad.at) > Self.noteLife
            case .finished: now.timeIntervalSince(pad.at) > Self.finishedLife
            case .permission: false
            }
        }
        return pads.count != before
    }

    mutating func removeAll() { pads.removeAll() }

    /// Whether the pointer is close enough to wake the pet: inside `frame` grown by the radius.
    static func isNear(_ mouse: CGPoint, frame: CGRect) -> Bool {
        frame.insetBy(dx: -wakeRadius, dy: -wakeRadius).contains(mouse)
    }

    /// The face: a question beats everything, then a turn that just ended, then what running
    /// sessions are doing.
    static func mood(asking: Bool, flash: FrogMood?, live: [FrogMood]) -> FrogMood {
        if asking { return .waiting }
        if let flash { return flash }
        guard !live.isEmpty else { return .idle }
        // Several sessions at once: the busiest face wins (writing over reading over thinking).
        for m in [FrogMood.working, .reading, .thinking] where live.contains(m) { return m }
        return .working
    }

    /// How far the pupils shift toward the pointer: a unit direction scaled to a few points,
    /// zero when the pointer is on the eye. `eye` and `mouse` are in the same space, y up.
    static func gaze(from eye: CGPoint, to mouse: CGPoint, reach: CGFloat = 2.5) -> CGSize {
        let (dx, dy) = (mouse.x - eye.x, mouse.y - eye.y)
        let length = (dx * dx + dy * dy).squareRoot()
        guard length > 1 else { return .zero }
        return CGSize(width: dx / length * reach, height: dy / length * reach)
    }
}

/// Where the frog hangs: the top of the screen beside the notch, inside the menu bar. On a
/// display without a notch it hangs from the same edge at the middle of the screen.
struct PetPerch: Equatable {
    /// The screen x of the edge it hangs beside (the notch's right wall), and the screen's top.
    var x: CGFloat
    var top: CGFloat
    /// The menu bar's height: the frog is sized to hang inside it.
    var bar: CGFloat
    /// The notch, when the screen has one (screen coordinates).
    var notch: CGRect?
}

/// Where the pet's panel sits and how big it is. The panel is only ever as large as what it
/// draws, so it never covers (or takes clicks from) anything it isn't showing.
enum PetLayout {
    /// The menu bar's height when the screen can't say (it hides, or a space is full screen).
    static let fallbackBar: CGFloat = 24
    /// The chat that drops from the notch when the frog is hovered or clicked.
    static let composerHeight: CGFloat = 340
    static let composerWidth: CGFloat = 360
    static let padHeight: CGFloat = 26
    static let padSpacing: CGFloat = 5
    static let padWidth: CGFloat = 230
    /// Between the notch's wall and the frog's hand, and between the frog and its wing.
    static let gap: CGFloat = 3

    /// The rig's `size` for a menu bar: a hanging frog is about 1.2 of its sitting box from
    /// its grip to its toes, and the whole of it stays inside the bar.
    static func face(bar: CGFloat) -> CGFloat {
        min(32, max(18, (bar / 1.22).rounded(.down)))
    }

    /// The frog's slot: its box plus room either side for the bent arm and the sway.
    static func slot(bar: CGFloat) -> CGSize {
        CGSize(width: (face(bar: bar) * 1.4).rounded(.up), height: bar)
    }

    /// Where the frog's box starts in its slot, and the point its hand holds (in the rig's
    /// own space: the box's top left is the origin, y down). Left of the box's middle, so it
    /// hangs by its left arm with its head clear to the right.
    static func boxInset(bar: CGFloat) -> CGFloat { face(bar: bar) * 0.2 }
    static func grip(bar: CGFloat) -> CGPoint {
        let s = face(bar: bar)
        return CGPoint(x: s * 0.1, y: s * 0.08)
    }

    /// A pad in the wing is as tall as the bar leaves room for.
    static func chip(bar: CGFloat) -> CGFloat { min(padHeight, bar - 4) }

    /// - wing: a pad (or a word) held out along the menu bar, beside the frog.
    /// - dropped: pad rows below the bar (the rest of them, while hovered).
    /// - chat: the transcript, below those.
    static func size(bar: CGFloat, wing: Bool = false, dropped: Int = 0, chat: Bool = false) -> CGSize {
        let slot = slot(bar: bar)
        var width = slot.width
        if wing { width += gap + padWidth }
        if dropped > 0 { width = max(width, padWidth) }
        if chat { width = max(width, composerWidth) }
        var height = bar + CGFloat(dropped) * (padHeight + padSpacing)
        if chat { height += composerHeight + padSpacing }
        return CGSize(width: width, height: height)
    }

    /// The perch on a screen. `safeTop` and the two areas are `NSScreen`'s (`safeAreaInsets.top`,
    /// `auxiliaryTopLeftArea`, `auxiliaryTopRightArea`): with a notch they bound it; without,
    /// the frog hangs at the middle of the top edge.
    static func perch(frame: CGRect, visible: CGRect, safeTop: CGFloat, left: CGRect?, right: CGRect?) -> PetPerch {
        let menuBar = frame.maxY - visible.maxY
        if safeTop > 0, let left, let right, right.minX > left.maxX {
            let notch = CGRect(x: left.maxX, y: frame.maxY - safeTop, width: right.minX - left.maxX, height: safeTop)
            return PetPerch(x: notch.maxX, top: frame.maxY, bar: safeTop, notch: notch)
        }
        return PetPerch(x: frame.midX, top: frame.maxY, bar: menuBar >= 20 ? menuBar : fallbackBar, notch: nil)
    }

    /// The panel's frame: its top left is just right of the perch, and it grows right and
    /// down from there, never back across the middle of the screen.
    static func frame(_ perch: PetPerch, size: CGSize) -> CGRect {
        CGRect(x: perch.x + gap, y: perch.top - size.height, width: size.width, height: size.height)
    }

    /// Where its eyes are, in screen coordinates, for the gaze.
    static func eye(_ perch: PetPerch) -> CGPoint {
        let s = face(bar: perch.bar)
        return CGPoint(x: perch.x + gap + boxInset(bar: perch.bar) + s * 0.55, y: perch.top - s * 0.45)
    }
}

/// The frog pet: a small frog hanging beside the notch that rests until something needs
/// you, then holds it out as a pad along the menu bar. Fed by the same conversation events as notifications
/// (`MacEffects`); clicking a pad brings frog forward on that session.
@MainActor
@Observable
final class Pet {
    static let shared = Pet()

    static let defaultsKey = "showPet"
    static var wanted: Bool {
        FeatureFlags.pet && (UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true)
    }

    private(set) var brain = PetBrain()
    /// Off while the pet is hidden or flagged out: it then takes no pads and makes no sound,
    /// so showing it again never brings back stale ones.
    private(set) var enabled = true
    /// Pupil offset toward the pointer, in the mark's grid units (y down), for `FrogFace.look`.
    private(set) var gaze: CGSize = .zero
    /// Sessions with a turn running now (`MacEffects.live`).
    private(set) var running: Set<String> = []

    /// A turn just ended: a hop of joy, or a slump when it failed. Gone after a moment.
    private(set) var flash: FrogMood?
    /// The finished pad whose reply field is open, in place of the pad. Derived from the
    /// pads, so a pad that fades or is pushed out takes its field (and the keyboard) with it.
    var replying: String? {
        guard let id = replyTarget, brain.pads.contains(where: { $0.id == id }) else { return nil }
        return id
    }
    private var replyTarget: String?

    /// The face it wears, from the moods the app mark already has (`PetBrain.mood`). Each
    /// running session's face is the one its activity pill wears (`Conversation.mood`); one
    /// that isn't open here reads as working.
    var mood: FrogMood {
        let live = running.map { id -> FrogMood in
            switch face(id) {
            case .reading?: .reading
            case .thinking?: .thinking
            default: .working
            }
        }
        // Asleep with nothing running, a turn's end isn't worth opening its eyes for.
        return PetBrain.mood(asking: brain.pads.contains { $0.kind == .permission }, flash: awake ? flash : nil, live: live)
    }
    /// Bumped whenever the pet should hop: a pad arrived, or it was poked.
    private(set) var hops = 0
    /// A word or two over its head, gone after a moment.
    private(set) var quip: String?

    /// The chat beside the frog is open: the one time the pet's panel takes the keyboard.
    private(set) var composing = false
    /// The frog's own conversation, the one the chat shows.
    let chat = PetChat()

    /// The pointer has rested on the pet (`PetBrain.dwell`): it opens up, showing every pad
    /// and its conversation, until the pointer leaves.
    private(set) var hovering = false
    /// The menu bar's height where it hangs (`PetPerch.bar`), set by its window.
    var bar = PetLayout.fallbackBar

    /// Awake while it has something to show, someone near, something to say, or its message
    /// box open.
    var awake: Bool { brain.awake || quip != nil || composing || replying != nil }
    /// The panel takes the keyboard only for a text field: the chat, or a reply.
    var wantsKeys: Bool { composing || replying != nil }
    /// Rows it is showing: its pads, plus the quip while there is one.
    var rows: Int { brain.pads.count + (quip == nil ? 0 : 1) }
    /// Something is held out along the menu bar: a word, or the newest pad.
    var wing: Bool { rows > 0 }
    /// The pads below the bar: all but the one in the wing, while it's opened up (or one of
    /// them has its reply field open). A word in the wing pushes every pad down.
    var dropped: [PetPad] {
        let rest = quip == nil ? Array(brain.pads.dropFirst()) : brain.pads
        guard hovering || composing || rest.contains(where: { $0.id == replying }) else { return [] }
        return rest
    }
    /// The transcript is down: clicked open, or peeked at by hovering.
    var chatShown: Bool { composing || hovering }

    @ObservationIgnored private var hoverSince: Date?
    /// Closed by hand: don't peek again until the pointer has left.
    @ObservationIgnored private var dismissed = false
    @ObservationIgnored private var window: PetWindow?
    @ObservationIgnored private var focusObserver: NSObjectProtocol?
    @ObservationIgnored private var quipTask: Task<Void, Never>?
    @ObservationIgnored private var flashTask: Task<Void, Never>?
    /// How a reply finds its session: open here, or resumed in the background
    /// (`SessionBroker.conversation(for:)`). Tests swap it.
    @ObservationIgnored var reach: (String) -> Conversation? = { SessionBroker.shared.conversation(for: $0) }
    /// A running session's face (`Conversation.mood`), nil when it isn't open here. Tests swap it.
    @ObservationIgnored var face: (String) -> FrogMood? = { Library.shared.conversation($0)?.mood }


    // MARK: Lifecycle

    /// Show or hide to match the setting. Never in a test host: its tests fail on any window.
    func sync() {
        guard !SingleInstance.isTesting else { return }
        setEnabled(Self.wanted)
        if enabled { start() } else { stop() }
    }

    private func start() {
        guard window == nil else { return }
        let w = PetWindow(pet: self)
        window = w
        w.show()
        #if DEBUG
        // `-FrogPetDemo YES`: one pad of each kind, to see the pet holding something without
        // waiting for a session to finish.
        if UserDefaults.standard.bool(forKey: "FrogPetDemo") {
            hold(PetPad(id: "demo-finished", kind: .finished, title: "fix flaky auth test", detail: "finished", session: nil, row: nil))
            hold(PetPad(id: "demo-note", kind: .note, title: "release build", detail: "tests pass, ready to tag", session: nil, row: nil))
            hold(PetPad(id: "demo-ask", kind: .permission, title: "frog", detail: "needs you: Bash", session: nil, row: nil))
        }
        #endif
        focusObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { Pet.shared.cameForward() }
        }
    }

    private func stop() {
        window?.close()
        window = nil
        if let focusObserver { NotificationCenter.default.removeObserver(focusObserver) }
        focusObserver = nil
    }

    func setEnabled(_ on: Bool) {
        enabled = on
        if !on {
            brain.removeAll()
            running.removeAll()
            composing = false
            hovering = false
            hoverSince = nil
            replyTarget = nil
            flash = nil
            chat.release()
        }
    }

    // MARK: What happens to it

    /// A turn ended. Only worth a pad when you aren't looking at frog, and only for a turn
    /// that ran to its end (a cancelled turn is something you did, not news).
    func turnEnded(title: String, session: String?, row: String?, end: EndReason?, frontmost: Bool = NSApp.isActive) {
        // Its own conversation's replies are in the chat beside it, not on a pad.
        guard !chat.owns(session), !chat.owns(row) else { return }
        // The face reacts to every turn that ends on its own, wherever you are.
        switch end {
        case .complete?: react(.done)
        case .error?: react(.sad)
        default: break
        }
        guard !frontmost, end == .complete, let key = row ?? session else { return }
        hold(PetPad(id: "finished-\(key)", kind: .finished, title: title, detail: "finished", session: session, row: row))
    }

    /// The model's own `Notify`. A silent one stays a transcript row, here as everywhere.
    /// Like the banner it rides beside, not while frog is in front: the note is on screen.
    func noted(title: String, body: String, urgency: NotifyUrgency, session: String?, row: String?, frontmost: Bool = NSApp.isActive) {
        guard urgency != .silent, !frontmost, !chat.owns(session) else { return }
        hold(PetPad(id: "note-\(UUID().uuidString)", kind: .note, title: title, detail: body, session: session, row: row))
    }

    /// A session stopped on a question, asked while you were elsewhere (in front, its card is
    /// already showing, the same rule the notification follows).
    /// `arg` is shown cut short (the pad is one line; its tooltip has the rest), and
    /// `decides` is whether Allow and Deny go on the pad.
    func asked(project: String, request: String, arg: String = "", decides: Bool = false, id: String, session: String?, row: String?, frontmost: Bool = NSApp.isActive) {
        guard !frontmost, !chat.owns(session) else { return }
        let line = arg.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let short = line.count > 60 ? String(line.prefix(60)) + "…" : line
        let what = short.isEmpty ? request : "\(request) \(short)"
        // With Deny and Allow beside it, the amber pad says it's a question; the room goes
        // to what is being asked.
        var pad = PetPad(id: id, kind: .permission, title: project, detail: decides ? what : "needs you: \(what)", session: session, row: row)
        pad.decides = decides
        hold(pad)
    }

    /// A session's turn started or stopped: the pet pumps its throat while any is running.
    func live(_ session: String, running on: Bool) {
        guard enabled, running.contains(session) != on else { return }
        if on { running.insert(session) } else { running.remove(session) }
    }

    func answered(_ id: String) {
        brain.remove(id)
        refit()
    }

    private func hold(_ pad: PetPad) {
        guard enabled else { return }
        let fresh = !brain.pads.contains { $0.id == pad.id }
        brain.add(pad)
        refit()
        if fresh {
            hops += 1
            FrogSounds.shared.play(.plip)
        }
    }

    private func cameForward() {
        brain.cameForward()
        refit()
    }

    // MARK: What you do to it

    /// Clicking a pad: frog comes forward on that session, and the pad is done.
    func take(_ pad: PetPad) {
        brain.remove(pad.id)
        refit()
        Library.shared.reveal(pad.session, row: pad.row)
    }

    /// Allow or Deny from the pad, with frog left where it is. A session that isn't open
    /// here any more can't be answered from outside it: frog comes forward on it instead.
    func decide(_ pad: PetPad, _ decision: Decision) {
        guard pad.decides, let c = conversation(pad), c.permission?.id == pad.id else { return take(pad) }
        brain.remove(pad.id)
        refit()
        c.answer(decision)
    }

    private func conversation(_ pad: PetPad) -> Conversation? {
        [pad.row, pad.session].compactMap { $0 }.lazy.compactMap { Library.shared.conversation($0) }.first
    }

    /// Open the one-line reply on a finished pad; it takes the keyboard (`wantsKeys`).
    func startReply(_ pad: PetPad) {
        guard pad.kind == .finished, pad.row ?? pad.session != nil else { return }
        replyTarget = pad.id
        refit()
    }

    func stopReply() {
        guard replyTarget != nil else { return }
        replyTarget = nil
        refit()
    }

    /// Send a follow-up to a finished pad's session without bringing frog forward: to the
    /// conversation open here, or one resumed in the background. When it can't be resumed
    /// (its folder is gone, or another engine holds its worktree) the pad stays, and a
    /// click on it opens the session in frog.
    func reply(_ pad: PetPad, _ text: String) {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty, let id = pad.row ?? pad.session else { return }
        replyTarget = nil
        guard let c = reach(id) else {
            say("couldn't reach it")
            return
        }
        c.submit(message, typed: true)
        brain.remove(pad.id)
        say("sent")
    }

    /// Clicking the frog opens the chat under it (and gives it the keyboard); clicking again
    /// closes it.
    func poke() {
        hops += 1
        FrogSounds.shared.play(.plip)
        if composing { return stopComposing() }
        composing = true
        chat.peek()
        refit()
    }

    /// Closed by hand: it stays shut, hover or not, until the pointer has gone away.
    func stopComposing() {
        guard composing || hovering else { return }
        composing = false
        hovering = false
        dismissed = true
        refit()
    }

    /// The panel took the keyboard while only peeked at (a click in its field): it's a
    /// conversation now, and stays open when the pointer leaves.
    func claimed() {
        guard hovering, !composing else { return }
        composing = true
        refit()
    }

    /// Say something to the frog: its one conversation, in the chat beside it. frog itself
    /// stays in the background.
    func send(_ text: String) {
        chat.send(text)
    }

    /// Open the frog's conversation in a frog window, full size.
    func openInWindow() {
        guard let id = chat.session else { return }
        stopComposing()
        Library.shared.reveal(id, row: id)
    }

    private func say(_ line: String, for seconds: Double = 1.6) {
        quip = line
        refit()
        quipTask?.cancel()
        quipTask = Task {
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            quip = nil
            refit()
        }
    }

    private func react(_ mood: FrogMood) {
        guard enabled else { return }
        flash = mood
        flashTask?.cancel()
        flashTask = Task {
            // As long as a conversation's own face celebrates (`Conversation.celebrate`).
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            flash = nil
        }
    }

    func hide() {
        UserDefaults.standard.set(false, forKey: Self.defaultsKey)
        sync()
    }

    // MARK: The pointer

    /// Called by the window's timer with the pointer in screen coordinates: `frame` is the
    /// panel's, `eye` where the frog's eyes are.
    func pointer(at mouse: CGPoint, frame: CGRect, eye: CGPoint, now: Date = .now) {
        let near = PetBrain.isNear(mouse, frame: frame)
        if near != brain.near {
            brain.near = near
            refit()
        }
        if brain.expire() { refit() }
        hover(over: frame.insetBy(dx: -3, dy: -3).contains(mouse), now: now)
        // The eyes follow only a pointer that's close; holding pads with nobody near, it
        // looks straight ahead (and the window's timer stays slow).
        guard near else {
            if gaze != .zero { gaze = .zero }
            return
        }
        let g = PetBrain.gaze(from: eye, to: mouse, reach: 36)
        // Screen y runs up, the view's runs down.
        let next = CGSize(width: g.width, height: -g.height)
        if abs(next.width - gaze.width) > 2 || abs(next.height - gaze.height) > 2 { gaze = next }
    }

    /// Opens up once the pointer has rested on it, and closes when the pointer leaves (a
    /// chat that was clicked open stays: `composing`).
    private func hover(over: Bool, now: Date) {
        guard over else {
            hoverSince = nil
            dismissed = false
            if hovering {
                hovering = false
                refit()
            }
            return
        }
        guard !hovering, !dismissed else { return }
        guard let since = hoverSince else {
            hoverSince = now
            return
        }
        guard now.timeIntervalSince(since) >= PetBrain.dwell else { return }
        hovering = true
        chat.peek()
        refit()
    }

    private func refit() { window?.refit() }
}
