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

    /// How far the pupils shift toward the pointer: a unit direction scaled to a few points,
    /// zero when the pointer is on the eye. `eye` and `mouse` are in the same space, y up.
    static func gaze(from eye: CGPoint, to mouse: CGPoint, reach: CGFloat = 2.5) -> CGSize {
        let (dx, dy) = (mouse.x - eye.x, mouse.y - eye.y)
        let length = (dx * dx + dy * dy).squareRoot()
        guard length > 1 else { return .zero }
        return CGSize(width: dx / length * reach, height: dy / length * reach)
    }
}

/// Where the pet's panel sits and how big it is. The panel is only ever as large as what it
/// draws, so it never covers (or takes clicks from) anything it isn't showing.
enum PetLayout {
    /// The mark's square (`FrogFace`'s size).
    static let face: CGFloat = 88
    /// The empty grid under the mark's feet (`FrogMark.feet`), which sits below the edge.
    static let feetGap: CGFloat = face * (1 - FrogMark.feet.y)
    /// Room over its head for a hop (the done hop rises 120 of the mark's 704 units).
    static let headroom: CGFloat = 16
    /// The frog's slot, awake: the mark standing on the edge, with room to hop.
    static let frog = CGSize(width: face, height: face - feetGap + headroom)
    /// Asleep, only its eyes show above the bottom edge.
    static let asleepHeight: CGFloat = 36
    /// The chat that opens beside the frog when it's clicked: its conversation and a field.
    static let composerHeight: CGFloat = 340
    static let composerWidth: CGFloat = 360
    static let padHeight: CGFloat = 26
    static let padSpacing: CGFloat = 5
    static let padWidth: CGFloat = 230
    static let inset: CGFloat = 18

    static func size(awake: Bool, pads: Int, composing: Bool = false) -> CGSize {
        guard awake else { return CGSize(width: frog.width, height: asleepHeight) }
        guard pads > 0 || composing else { return frog }
        var stack = CGFloat(pads) * (padHeight + padSpacing)
        if composing { stack += composerHeight + padSpacing }
        return CGSize(width: composing ? composerWidth : padWidth, height: frog.height + stack)
    }

    /// Bottom left of the usable screen (above the Dock when it shows, at the screen edge when
    /// it hides): the corner a full-size window is least likely to have anything in.
    static func origin(visible: CGRect) -> CGPoint {
        CGPoint(x: visible.minX + inset, y: visible.minY)
    }
}

/// The frog pet: a small frog at the bottom of the screen that sleeps until something needs
/// you, then holds it out as a pad. Fed by the same conversation events as notifications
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

    /// The face it wears, from the moods the app mark already has: head tilted and wide-eyed
    /// while a session is stopped on a question, throat pumping while frog is working, and
    /// otherwise breathing and blinking.
    var mood: FrogMood {
        if brain.pads.contains(where: { $0.kind == .permission }) { return .waiting }
        return running.isEmpty ? .idle : .working
    }
    /// Bumped whenever the pet should hop: a pad arrived, or it was poked.
    private(set) var hops = 0
    /// A word or two over its head, gone after a moment.
    private(set) var quip: String?

    /// The chat beside the frog is open: the one time the pet's panel takes the keyboard.
    private(set) var composing = false
    /// The frog's own conversation, the one the chat shows.
    let chat = PetChat()

    /// Awake while it has something to show, someone near, something to say, or its message
    /// box open.
    var awake: Bool { brain.awake || quip != nil || composing }
    /// Rows stacked above the frog: its pads, plus the quip while there is one.
    var rows: Int { brain.pads.count + (quip == nil ? 0 : 1) }

    @ObservationIgnored private var window: PetWindow?
    @ObservationIgnored private var focusObserver: NSObjectProtocol?
    @ObservationIgnored private var quipTask: Task<Void, Never>?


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
            chat.release()
        }
    }

    // MARK: What happens to it

    /// A turn ended. Only worth a pad when you aren't looking at frog, and only for a turn
    /// that ran to its end (a cancelled turn is something you did, not news).
    func turnEnded(title: String, session: String?, row: String?, end: EndReason?, frontmost: Bool = NSApp.isActive) {
        // Its own conversation's replies are in the chat beside it, not on a pad.
        guard !chat.owns(session), !chat.owns(row) else { return }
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
    func asked(project: String, request: String, id: String, session: String?, row: String?, frontmost: Bool = NSApp.isActive) {
        guard !frontmost, !chat.owns(session) else { return }
        hold(PetPad(id: id, kind: .permission, title: project, detail: "needs you: \(request)", session: session, row: row))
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

    /// Clicking the frog opens the chat beside it; clicking again closes it.
    func poke() {
        hops += 1
        FrogSounds.shared.play(.plip)
        composing.toggle()
        if composing { chat.peek() }
        refit()
    }

    func stopComposing() {
        guard composing else { return }
        composing = false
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

    func hide() {
        UserDefaults.standard.set(false, forKey: Self.defaultsKey)
        sync()
    }

    // MARK: The pointer

    /// Called by the window's timer with the pointer in screen coordinates.
    func pointer(at mouse: CGPoint, frame: CGRect) {
        let near = PetBrain.isNear(mouse, frame: frame)
        if near != brain.near {
            brain.near = near
            refit()
        }
        if brain.expire() { refit() }
        // The eyes follow only a pointer that's close; holding pads with nobody near, it
        // looks straight ahead (and the window's timer stays slow).
        guard near else {
            if gaze != .zero { gaze = .zero }
            return
        }
        // The eyes sit near the top of the frog, which is at the panel's bottom left.
        let eye = CGPoint(x: frame.minX + PetLayout.frog.width / 2, y: frame.minY + PetLayout.frog.height * 0.7)
        let g = PetBrain.gaze(from: eye, to: mouse, reach: 36)
        // Screen y runs up, the view's runs down.
        let next = CGSize(width: g.width, height: -g.height)
        if abs(next.width - gaze.width) > 2 || abs(next.height - gaze.height) > 2 { gaze = next }
    }

    private func refit() { window?.refit() }
}
