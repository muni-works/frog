import Foundation
import Observation

/// Where a conversation's engine is: a `frog --serve` process on this Mac, or frog on your Mac
/// seen from a phone. The conversation doesn't care which.
@MainActor
protocol ConversationLink: AnyObject {
    /// Every event, then `nil` once when the link ends.
    var onEvent: (Envelope?) -> Void { get set }
    func send(_ op: Op)
    /// Ask it to end (it ends with `nil`).
    func stop()
    /// `stop()`, saying why (the Mac logs it beside the engine's exit).
    func stop(reason: String)
    /// Why it ended on its own, for the transcript.
    var endDescription: String { get }
    /// Whether the engine is still there to send events. A conversation that thinks it's
    /// busy reconciles from the session log when this goes false, so "Working…" never
    /// outlives the engine it was watching.
    var isAlive: Bool { get }
}

extension ConversationLink {
    var isAlive: Bool { true }
    func stop(reason: String) { stop() }
    /// No-op for links without a process of their own (the phone bridge); the Mac's engine
    /// process overrides it.
    func forceKill(reason: String) {}
}

/// What a platform does when things happen in a conversation: sounds, the Mac's sidebar and
/// notifications, the phone's Live Activity. Set once at launch (`Conversation.effects`).
@MainActor
protocol ConversationEffects: AnyObject {
    /// A turn finished, live (not history).
    func turnEnded(_ c: Conversation, turn: TurnState)
    /// Frog asks, live.
    func asked(_ c: Conversation, _ request: PermissionRequest)
    /// You answered (or it stopped waiting).
    func answered(_ c: Conversation, permission id: String)
    /// Running or waiting on you changed.
    func live(_ c: Conversation, running: Bool, waiting: Bool)
    /// The model asked for the person's attention (its `Notify` tool), live.
    func notified(_ c: Conversation, _ note: NotifyNote)
    /// The engine named the session (the model's own rename, the titler, a rename elsewhere).
    func titled(_ c: Conversation)
}

extension ConversationEffects {
    func titled(_ c: Conversation) {}
}

/// A `Notify` the model asked for: a banner, a bounce, a push — whatever this platform does.
struct NotifyNote: Equatable, Sendable {
    /// A few words, like a session title; nil means name the session.
    var title: String?
    var body: String
    var urgency: NotifyUrgency
}

/// A session: folds its engine's events into turns, and sends it what you do.
@MainActor
@Observable
final class Conversation {
    let folder: URL
    private(set) var sessionID: String?
    private(set) var status: Status?
    /// The configured MCP servers and their state, from the engine's `mcp_servers`. Kept even
    /// when everything is fine so the composer can say when one a person configured needs a
    /// sign-in — the case where its tools are silently missing from the model's list.
    private(set) var mcpServers: [McpServerReport] = []

    /// Servers someone configured that want a sign-in, so their tools are missing from the
    /// model's list right now. Nil when there are none: the transcript card for them shows
    /// only when there's something to say.
    var signedOutServers: [McpServerReport]? {
        let out = mcpServers.filter { !$0.connected && $0.needsAuth }
        return out.isEmpty ? nil : out
    }
    private(set) var turns: [TurnState] = [] {
        didSet {
            // Published apart from `turns` so views that only need "has anything been said"
            // don't rebuild on every streamed delta (see `started`).
            let now = !turns.isEmpty
            if now != started { started = now }
        }
    }
    /// Whether anything has been said here. For views that only need that (the composer's
    /// placeholder, its folder bar, its location picker): reading `turns` instead makes them
    /// rebuild on every streamed delta, which is 30 a second while a turn runs.
    private(set) var started = false
    private(set) var busy = true
    /// The Frog Cloud session this shows, when its engine is a sandbox (`CloudLink`).
    var cloudSession: String?
    /// A new Frog Cloud session still starting (`CloudStart`): its first message is the first
    /// turn, and that turn's live row says how far the start has got until the engine starts
    /// the turn. Gone once the row has handed over.
    private(set) var start: CloudStart?
    private(set) var progress: EngineProgress?
    /// The current progress update began. The UI uses this only to describe an in-flight
    /// request and animate its current stage; it never changes the engine's completion count.
    private(set) var progressSince: Date?
    /// The running turn's token pulse and output count (see `LivePulse`).
    @ObservationIgnored let pulse = LivePulse()
    /// A `Present` call's blocks so far, while its arguments stream; gone once its item starts.
    private(set) var presentPreview: Present?
    private(set) var permission: PermissionRequest?
    /// When the permission card went up, for the live row's "waited 6s".
    @ObservationIgnored private(set) var permissionAt: Date?
    /// When the question went up (an `Ask`, or the engine's quiet call).
    @ObservationIgnored private(set) var questionAt: Date?
    /// A question anchored on an item this transcript draws (a think or an answer): it draws
    /// under that row, not after the turn. An `Ask` call's question is its own step's.
    func drawsQuestionInline(_ q: Question) -> Bool {
        guard !q.item.isEmpty, let item = turns.last?.items.first(where: { $0.id == q.item }) else { return false }
        return item.kind == .reasoning || item.kind == .message
    }

    /// When whatever is waiting on the person went up.
    var waitingSince: Date? {
        if permission != nil { return permissionAt }
        if question != nil { return questionAt }
        return nil
    }
    /// An MCP server waiting on the user.
    private(set) var elicitation: Elicitation?
    /// The model's open `Ask`.
    private(set) var question: Question?
    /// The model's suggested next prompt (its `Next` tool), until the next turn starts.
    private(set) var next: Next?
    struct Next: Equatable {
        var text: String
        var act: Bool
    }
    /// Files dropped anywhere on the conversation, for the composer to attach or mention.
    var dropped: [URL] = []
    /// The terminal and preview panes the engine shares with this session.
    let panes = PaneHub()
    @ObservationIgnored private var appCalls: [String: (JSONValue?, String?) -> Void] = [:]
    private(set) var failure: String?
    /// The session whose engine holds the worktree this conversation would run in, when that
    /// is why there's no engine (see `failure`). The transcript offers the owner instead of
    /// leaving the user to find it; nil for every other failure.
    var heldBy: String?
    /// A reopened session's history is on its way (until the engine's `synced`).
    private(set) var replaying = false
    /// The replay's history ended with a turn still open (another frog process is running
    /// it): once `synced` lands, that turn is running here too, like one started locally.
    @ObservationIgnored private var replayedOpenTurn = false
    /// When this conversation was opened: only what happens after makes a sound, posts a
    /// notification or counts in the stats. Nil for previews, which never do.
    @ObservationIgnored private var openedLive: Date?

    /// Whether an event (by its timestamp) is news: live, not history coming back.
    private func isNews(_ env: Envelope) -> Bool {
        guard !replaying, let opened = openedLive else { return false }
        return Date(timeIntervalSince1970: Double(env.created) / 1000) >= opened.addingTimeInterval(-2)
    }
    /// When this conversation was opened, so a slow load can say so and a quick one doesn't.
    @ObservationIgnored let opened = Date.now
    /// Events that arrived while replaying, folded in together once the history is all here.
    @ObservationIgnored private var held: [Envelope] = []
    private(set) var title: String?
    /// PRs bound to the session (the engine's `Prs`): the composer's git line.
    private(set) var prs: [PrBinding] = []
    /// Where the agent moved this conversation (`UseFolder`), if not the folder it runs in.
    /// The pane reopens it there once the turn is over (see `Panes.move`).
    private(set) var movedTo: URL?
    /// A short-lived status line (info notices), shown above the composer.
    private(set) var toast: String?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    /// Cloud fallback is important enough to stay visible above the composer for the turn.
    private(set) var fallbackNotice: String?
    /// The context overflowed and compaction failed (the engine's `compaction_failed`): the
    /// session can't go on as it is. True until the rescue op is answered — one line with a
    /// "start a carried-forward session" action until then.
    private(set) var overflowRescue = false
    /// The last successful compaction's receipt (the engine's `compacted` event): what was
    /// kept, for the carried-forward banner at the transcript's top. Nil until one runs, or
    /// in engines with no session store (older logs replay without it too).
    private(set) var carriedForward: KeptSummary?
    /// Messages sent while a turn was running; they go out in order as the engine frees up.
    private(set) var queue: [Queued] = []

    /// The user pressed stop on the running turn (cleared when the next one starts), so a
    /// restart can tell a turn they stopped from one a crash or quit cut off.
    private(set) var userStopped = false
    /// The last event's seq, so a reconciliation can ask the log for only what's new.
    @ObservationIgnored private(set) var lastSeq: UInt64 = 0
    /// When the last event arrived; a busy conversation whose engine has gone quiet for this
    /// long reconciles from the session log (see `watchdog`).
    @ObservationIgnored private var lastEventAt = Date.now
    /// Streamed text waiting to be folded in, a frame's worth at a time: each write to `turns`
    /// invalidates every view that reads it, and a fast model streams hundreds of deltas a
    /// second (see `flushDeltas`).
    @ObservationIgnored private var pendingDeltas: [(id: String, delta: Delta)] = []
    @ObservationIgnored private var deltaFlush: DispatchWorkItem?
    /// Reads a session log's durable events after a seq (the Mac reads `~/.local/share/frog/`
    /// itself; tests feed a fixture). Nil means there's nothing to reconcile from.
    @ObservationIgnored static var logReader: ((String, UInt64) async -> [Envelope])?
    /// Reconciles busy state from the log when the engine is gone.
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    /// Reopened after the app restarted, with the interrupted turn picked back up.
    var resumedAfterRestart = false
    /// The turn was suspended by an app update's drain, and this relaunch carries it on
    /// (with the update notice, not the crash one).
    var suspendedByUpdate = false
    /// `continueInterrupted` called before the engine could take it: it goes first.
    @ObservationIgnored private var continuePending = false
    /// The note a pending continue carries (the update note, or none for a crash resume).
    @ObservationIgnored private var continueNote: String?
    /// Messages from other sessions sent to the engine (`deliver`) that no turn has taken yet.
    /// The engine queues them behind whatever it's doing; between a turn's `idle` and the
    /// next delivered turn's `turn_started`, this is the only sign the engine has work.
    @ObservationIgnored private(set) var pendingDeliveries = 0
    /// Those messages themselves, oldest first, for the composer's pending strip.
    private(set) var pendingMessages: [SessionMessage] = []
    /// Counts what you've sent (a message, a queued one, a new session's first): the transcript
    /// goes to its end and pins there on each, wherever you were reading.
    private(set) var sends = 0
    /// Background wakes the engine parked for the next turn boundary, in order (its
    /// `queued_events`): they flush with the next turn, whatever starts it.
    private(set) var queuedEvents: [String] = []
    /// Background work running in the engine (Monitors, background jobs and Tasks), as its last
    /// `background` event said. It outlives the turn that started it and dies with the engine,
    /// so an engine with any is never let go. Observed: the sidebar's background agent rows
    /// show only while it's above zero (it changes only when a piece starts or ends).
    private(set) var backgroundRunning = 0
    /// Background agents' runs (`Task {background: true}`) by job id, folded from their
    /// `subagent` events: they have no item in the parent's turn. For their sidebar rows.
    private(set) var agentRuns: [String: SubagentRun] = [:]
    /// Background work by id, from its durable start and end events (replayed with the log):
    /// what a wake's event row names and links to. Live progress isn't kept here, so a job's
    /// output never re-renders the transcript.
    private(set) var jobs: [String: BackgroundJob] = [:]

    /// Queued messages taken back out (their "x"), for the composer to put back in its field.
    var restored: [Queued] = []

    /// A message sent while a turn was running. `typed`: as `submit`'s.
    struct Queued: Equatable {
        var text: String
        var images: [ToolImage] = []
        var typed = false

        /// The composer's field and attachments with this message back in them: its text first,
        /// then a blank line and whatever was already typed; its images ahead of the rest.
        func restore(into draft: String, attachments: [ToolImage]) -> (text: String, images: [ToolImage]) {
            let kept = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : draft
            let text = [self.text, kept].filter { !$0.isEmpty }.joined(separator: "\n\n")
            return (text, images + attachments)
        }
    }

    @ObservationIgnored private(set) var link: ConversationLink?
    @ObservationIgnored private let replayOnStart: Bool
    /// What this platform does when things happen (see `ConversationEffects`).
    @ObservationIgnored static var effects: ConversationEffects?
    /// Carries out the model's session tools (the Mac's `SessionBroker`); answer with
    /// `replySession`. Without one, requests get an error.
    @ObservationIgnored static var sessionRequests: ((Conversation, SessionRequest) -> Void)?
    /// The user sent something in this conversation (session-message rate limits reset).
    @ObservationIgnored static var userActivity: ((Conversation) -> Void)?
    /// A new permission prompt opened (the Mac's `SessionBroker` escalates it to a parent).
    @ObservationIgnored static var permissionRequests: ((Conversation, PermissionRequest) -> Void)?
    /// The person answered a permission prompt (the Mac's opt-in funnel events, `Funnel.decided`).
    @ObservationIgnored static var decided: ((PermissionRequest, Decision) -> Void)?
    /// Counts of live happenings, for haptics and the frog's face.
    private(set) var stepsDone = 0
    private(set) var turnsDone = 0
    /// Bumped when a change could add a file diff (an `item_completed` of a tool call, a turn
    /// end). `sessionChanges` walks every turn's diffs; observers that only need "did the
    /// changes list change" read this instead of the walk (the toolbar's pill, per body pass).
    private(set) var changesVersion = 0
    /// A turn just finished: the frog is pleased (or sad) for a moment.
    private(set) var justFinished = false
    @ObservationIgnored private var finishedTask: Task<Void, Never>?
    @ObservationIgnored private var sawFirstIdle = false
    /// The engine is being let go of (`stop()` was called).
    @ObservationIgnored private(set) var stopping = false
    /// A memory command (`/remember` …) is waiting for its answer, which arrives as a notice.
    @ObservationIgnored private var awaitingCommand = false
    /// A notice to show once the transcript has loaded.
    @ObservationIgnored private var pendingFlash: (String, Bool)?
    /// Called when the session id changes or a turn ends, so the sidebar can refresh.
    @ObservationIgnored var onSessionChange: (() -> Void)?
    /// Called alongside `onSessionChange` by a workspace that mirrors the session id (`Workspace.
    /// currentSession`): the second link a conversation hands its pane after being shown.
    @ObservationIgnored var sessionChanged: (() -> Void)?
    /// The engine exited on its own (not stopped).
    @ObservationIgnored var onExit: (() -> Void)?

    /// A conversation over `link`. `replay`: a session with history, which the link replays on
    /// `subscribe` up to a `synced`; until then nothing shows busy and anything sent waits.
    /// `failure`: the link couldn't start.
    ///
    /// `history`: the session's log, read here (see `SessionHistory`). Its newest rows are
    /// folded in now, before the engine has started, so the transcript is on screen at once; the
    /// engine is asked only for what came after them, and older turns fill in from the log
    /// off the main thread (`olderPending` until they have).
    init(folder: URL, link: ConversationLink?, replay: Bool, session: String? = nil, failure: String? = nil,
         history: SessionHistory? = nil) {
        self.folder = folder
        openedLive = Date()
        replayOnStart = replay
        sessionID = session
        guard let link else {
            self.failure = failure
            busy = false
            return
        }
        self.link = link
        link.onEvent = { [weak self] env in self?.handle(env) }
        panes.send = { [weak link] op in link?.send(op) }
        if replay {
            // Ask for the history straight away: the engine answers while it's still starting
            // up (connecting MCP servers, loading the model). Nothing is running, so it isn't
            // shown busy meanwhile; anything sent waits for the transcript (see `submit`).
            replaying = true
            busy = false
            if let history {
                (history.meta + history.tail).forEach(apply)
                self.history = history
                olderEnd = history.tailStart
                olderPending = olderEnd > 0
            }
            link.send(.subscribe(after: lastSeq))
            if olderPending { fillOlder() }
        }
    }

    /// A Frog Cloud session on screen. Its history comes over the gateway as a burst, like a
    /// reopened local session's: held until the link says `synced` and folded in at once, so it
    /// opens whole at its end instead of building up event by event (Cam, 2026-11-19: "everything
    /// streams in individually"). Only what arrives after streams.
    static func cloud(folder: URL, link: CloudLink, session: String) -> Conversation {
        let c = Conversation(folder: folder, link: link, replay: false, session: session)
        c.replaying = true
        c.cloudSession = session
        return c
    }

    /// Where older turns come from: the log the newest rows were read from, and how far back
    /// they've been folded in (an index into its events; 0 once all of it is).
    @ObservationIgnored private var history: SessionHistory?
    /// Finished turns' file changes, by turn (see `sessionChanges`).
    @ObservationIgnored var changesCache: [TurnState.ID: (count: Int, changes: [FileChange])] = [:]
    @ObservationIgnored private var olderEnd = 0
    @ObservationIgnored private var olderFill: Task<Void, Never>?
    /// Older turns are still being read from the log (the transcript's top shows it).
    private(set) var olderPending = false
    /// Rows per chunk of older history: each is decoded off the main thread and folded in at
    /// once, before the turns already here.
    static var olderChunkRows = 400
    /// How long after opening older turns start folding in.
    static var olderDelayMs = 250

    /// Read the rest of the history, newest first, a chunk at a time.
    private func fillOlder() {
        guard olderFill == nil, let history else { return }
        olderFill = Task { [weak self] in
            // After the transcript has opened on the newest rows: folding in older turns is
            // main-thread work too, and it isn't what you're looking at.
            try? await Task.sleep(for: .milliseconds(Self.olderDelayMs))
            while let end = self?.olderEnd, end > 0 {
                let rows = Self.olderChunkRows
                let chunk = await Task.detached(priority: .userInitiated) {
                    history.olderChunk(before: end, rows: rows)
                }.value
                guard let self, !Task.isCancelled else { return }
                self.prepend(chunk.events)
                self.olderEnd = chunk.start
            }
            self?.olderPending = false
            self?.olderFill = nil
        }
    }

    /// Fold older turns' events and put them before the turns here. Folded apart (they're whole
    /// turns, and history: nothing in them is news), so nothing here changes but the list.
    private func prepend(_ events: [Envelope]) {
        // Replaying, so it reports nothing anywhere (the sidebar, the watchdog).
        let older = Conversation(preview: folder, reopened: true)
        events.forEach(older.apply)
        guard !older.turns.isEmpty else { return }
        if title == nil { title = older.title }
        if movedTo == nil { movedTo = older.movedTo }
        turns.insert(contentsOf: older.turns, at: 0)
        itemAt = [:]
        for t in turns.indices {
            for i in turns[t].items.indices { itemAt[turns[t].items[i].id] = (t, i) }
        }
        changesVersion += 1
    }

    /// Something to show: the history is in, or its newest rows are.
    var showable: Bool { !replaying || !turns.isEmpty }

    /// An engine-less conversation that only renders events fed to `ingest` (previews, snapshots).
    /// `reopened`: as if resuming a session, whose history is fed in up to a `synced`.
    init(preview folder: URL, reopened: Bool = false) {
        self.folder = folder
        replayOnStart = reopened
        replaying = reopened
        busy = false
    }

    /// Apply an event as if the engine had sent it.
    func ingest(_ env: Envelope) {
        handle(env)
    }

    // MARK: - Actions

    /// `typed`: the person typed (or dictated) it in the composer (`Op.submit`); only the
    /// composer's send passes true, never the app's own prompts.
    func submit(_ text: String, images: [ToolImage] = [], typed: Bool = false) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !images.isEmpty else { return }
        Self.userActivity?(self)
        sends += 1
        if busy || replaying {
            queue.append(Queued(text: text, images: images, typed: typed))
            return
        }
        if text.hasPrefix("!") {
            let command = String(text.dropFirst()).trimmingCharacters(in: .whitespaces)
            turns.append(TurnState(number: nil, input: text, end: .complete, sentAt: .now))
            busy = true
            link?.send(.shell(command))
            return
        }
        if Self.isMemoryCommand(text) {
            // The engine answers these itself: no turn, just a notice.
            turns.append(TurnState(number: nil, input: text, end: .complete, sentAt: .now))
            busy = true
            awaitingCommand = true
            link?.send(.submit(text, images: [], typed: typed))
            return
        }
        turns.append(TurnState(number: nil, input: text, images: images, sentAt: .now))
        busy = true
        link?.send(.submit(text, images: images, typed: typed))
    }

    /// A new cloud session's first message (`CloudStart`): drawn as the first turn now and sent
    /// now, not queued behind the link's first idle. The link holds it until the socket is live
    /// (as the web does), and the engine's `turn_started` for it hands the row over.
    func open(_ start: CloudStart) {
        self.start = start
        sends += 1
        turns.append(TurnState(number: nil, input: start.text, sentAt: start.since))
        busy = true
        link?.send(.submit(start.text, images: [], typed: start.typed))
    }

    /// A fresh start for a first turn whose start failed: the same turn (its text may be what
    /// was typed instead), a new `start`, and the message sent again.
    func restart(_ start: CloudStart) {
        guard let i = turns.indices.first, turns[i].number == nil, !turns[i].finished else { return }
        turns[i].input = start.text
        self.start = start
        sends += 1
        busy = true
        link?.send(.submit(start.text, images: [], typed: start.typed))
    }

    /// The start failed: the row says why, and nothing is running.
    func startFailed(_ why: String) {
        guard let start, start.handedAt == nil else { return }
        start.fail(why)
        busy = false
    }

    /// The sandbox is up but no turn came: the first message (or what was typed instead) goes
    /// again, to the same session, as the same first turn.
    /// `typed`: `text` is what the person typed instead. Try again's resend of the message as
    /// it was is the app's, so it goes untyped.
    func resendStart(_ text: String? = nil, typed: Bool = false) {
        guard let start, start.handedAt == nil, let i = turns.indices.first, turns[i].number == nil else { return }
        let typed = text != nil && typed
        let text = text ?? turns[i].input
        turns[i].input = text
        start.resent()
        busy = true
        link?.send(.submit(text, images: [], typed: typed))
    }

    /// Whether `turn`'s live row is the start's (`CloudStart`): the first turn, until the row has
    /// handed over to the turn's own.
    func startCovers(_ turn: TurnState) -> Bool {
        start != nil && turn.id == turns.first?.id
    }

    /// The engine is free: everything queued goes as the next turn, together, in order, each
    /// message its own block (and bubble). A `!command` or memory command can't join a turn,
    /// so one at the front goes alone, and the run of messages before the next one goes after.
    /// Each message keeps its own `typed`: a queued git prompt never borrows a typed one's.
    private func flushQueue() {
        guard !queue.isEmpty else { return }
        let head = queue.removeFirst()
        guard Self.joinable(head.text) else { return submit(head.text, images: head.images, typed: head.typed) }
        var more: [MessagePart] = []
        while let next = queue.first, Self.joinable(next.text) {
            more.append(MessagePart(text: next.text, images: next.images, typed: next.typed))
            queue.removeFirst()
        }
        guard !more.isEmpty else { return submit(head.text, images: head.images, typed: head.typed) }
        turns.append(TurnState(number: nil, input: head.text, images: head.images, more: more, sentAt: .now))
        busy = true
        link?.send(.submit(head.text, images: head.images, more: more, typed: head.typed))
    }

    private static func joinable(_ text: String) -> Bool {
        !text.hasPrefix("!") && !isMemoryCommand(text)
    }

    /// A press on a `Present` actions button: the model gets `send` (or the label) as the
    /// user's next message.
    func act(_ choice: Present.Choice) {
        let text = (choice.send ?? "").isEmpty ? choice.label : choice.send!
        next = nil
        if busy || replaying {
            queue.append(Queued(text: text, images: []))
            return
        }
        turns.append(TurnState(number: nil, input: text, sentAt: .now))
        busy = true
        link?.send(.act(label: choice.label, send: choice.send ?? ""))
    }

    private static func isMemoryCommand(_ text: String) -> Bool {
        let name = text.split(whereSeparator: \.isWhitespace).first ?? ""
        return ["/remember", "/forget", "/memory", "/recall"].contains(String(name))
    }

    /// Take a queued message back for editing: it leaves the queue and goes back to the
    /// composer (see `restored`), not away.
    func unqueue(at index: Int) {
        guard queue.indices.contains(index) else { return }
        restored.append(queue.remove(at: index))
    }

    /// The composer's field and attachments with every taken-back message restored, oldest
    /// first; `restored` is emptied. `untyped`: the field's untyped origin (`ComposerTyped`)
    /// before, and after: the whole new field when any piece of it is text the person didn't
    /// type (a message that went untyped, or the field still the unedited fill it was), else nil.
    func takeRestored(into draft: String, attachments: [ToolImage], untyped: String? = nil) -> (text: String, images: [ToolImage], untyped: String?) {
        let back = restored
        restored = []
        let out = back.reversed().reduce((text: draft, images: attachments)) { $1.restore(into: $0.text, attachments: $0.images) }
        let fill = untyped != nil && !ComposerTyped.sent(draft, untyped: untyped)
        return (out.text, out.images, back.contains { !$0.typed } || fill ? out.text : nil)
    }

    func interrupt() {
        userStopped = true
        link?.send(.interrupt)
    }

    /// Nothing queued may start this session's next turn: the engine drops the session
    /// messages in its inbox, and the composer's queued sends go back to the field (taken
    /// back, like their "x", never lost). A stop that should stay stopped, and an archive.
    func clearInbox() {
        pendingDeliveries = 0
        pendingMessages.removeAll()
        restored.append(contentsOf: queue)
        queue.removeAll()
        continuePending = false
        continueNote = nil
        link?.send(.clearInbox)
    }

    /// The pending strip's "Dismiss all": the parked wakes never run, and the engine stops
    /// every pending timer and monitor so the stale ones can't wake again. Session messages
    /// and running jobs stay.
    func dismissWakes() {
        queuedEvents.removeAll()
        link?.send(.dismissWakes)
    }

    /// What an update drain saw: the engine stopped suspended, it had nothing running, or it
    /// never answered inside the budget (the app force-kills it and the turn resumes as a
    /// crash would).
    enum DrainOutcome: Equatable {
        case suspended
        case idle
        case timeout
    }

    /// Ask the engine to stop at a safe point for an app update. The op is sent, not
    /// awaited — every engine drains in parallel. Follow with `awaitDrain`.
    func sendDrain(deadline: Int64) {
        link?.send(.drain(deadline: deadline))
    }

    /// Wait for a `sendDrain` to land: once the turn ended suspended (`TurnEnded` with
    /// `suspended`, then `Idle`), the engine was already idle, or `seconds` passed. A drain
    /// never looks like a stop: `userStopped` stays false, and the turn ends `suspended`,
    /// never `cancelled`.
    func awaitDrain(within seconds: Double) async -> DrainOutcome {
        guard isLive else { return .timeout }
        if !busy { return .idle }
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, link?.isAlive == true {
            try? await Task.sleep(for: .milliseconds(50))
            // The suspended turn's end lands in `turns` like any end; `busy` goes false at
            // the `Idle` after it.
            if !busy { return turns.last?.end == .suspended ? .suspended : .idle }
        }
        return .timeout
    }

    /// Send the drain and wait for it (the one-conversation form; the update flow sends
    /// first to all, then waits on all).
    func drain(within seconds: Double) async -> DrainOutcome {
        sendDrain(deadline: Int64(Date().addingTimeInterval(seconds).timeIntervalSince1970 * 1000))
        return await awaitDrain(within: seconds)
    }

    /// Carry on the turn an app update suspended: its own note, so the model knows it wasn't
    /// its fault or the user's. Same shape as a crash-continue otherwise.
    func continueAfterUpdate() {
        resumedAfterRestart = true
        suspendedByUpdate = true
        if busy || replaying {
            continuePending = true
            continueNote = SUSPENDED_NOTE
            return
        }
        busy = true
        link?.send(.continue(note: SUSPENDED_NOTE))
    }

    /// Have the engine carry on with the turn a restart interrupted, ahead of anything queued.
    func continueInterrupted() {
        resumedAfterRestart = true
        if busy || replaying {
            continuePending = true
            return
        }
        busy = true
        link?.send(.continue())
    }

    /// Send a pending `continueInterrupted`; true if it went (the queue waits for its turn).
    private func flushContinue() -> Bool {
        guard continuePending else { return false }
        continuePending = false
        busy = true
        link?.send(.continue(note: continueNote))
        continueNote = nil
        return true
    }

    /// `note`, with a deny: why, sent back to the agent so it can adjust.
    /// `choice`: a Customize card's alternative ("Keep it just for me"), by its id.
    func answer(_ decision: Decision, note: String? = nil, choice: String? = nil) {
        guard let p = permission else { return }
        let note = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        // A Customize card is answered only with a choice the card offered, named by the
        // control that showed it (its primary button and ⌘↩, its alternative), and never
        // "always". A bare allow (a notification, the sidebar, a bridged or delegated answer)
        // sends nothing: the card stays open for the person. A plain card never names one.
        var decision = decision
        var choice = decision == .deny ? nil : choice
        if let proposal = p.proposal, decision != .deny {
            guard let picked = choice, let offered = proposal.choice(for: picked) else { return }
            decision = .allow
            choice = offered
        } else if p.proposal == nil {
            choice = nil
        }
        link?.send(.permission(id: p.id, decision: decision, note: note?.isEmpty == false ? note : nil, choice: choice))
        permission = nil
        Conversation.effects?.answered(self, permission: p.id)
        Conversation.decided?(p, decision)
    }

    /// Undo a Customize change by its receipt's handle; `customize_undone` answers on the receipt.
    func undo(_ handle: String) {
        link?.send(.undo(handle))
    }

    /// A Customize card on no row of the conversation ("Make it a rule" asks as `note:<id>`): it
    /// waits after the last turn, as a question with no item does.
    func drawsProposalLoose(_ p: PermissionRequest) -> Bool {
        p.proposal != nil && itemAt[p.item] == nil
    }

    /// "Make it a rule" on a note Frog kept: the engine answers with its Customize card.
    func noteToRule(_ note: NotedNote) {
        link?.send(.noteToRule(id: note.id, scope: note.scope))
    }

    /// The app's own settings, changed from a conversation (`setting_change`, live only): the app
    /// applies it (`CustomizeSettings` on the Mac). Unset in tests and previews: nothing changes.
    @MainActor static var applySetting: ((String, JSONValue) -> Void)?
    /// The app's settings the engine reads (`Op::Settings`): exactly the ids `applySetting`
    /// applies, plus their values. Every link sends them when it opens. Unset: none sent.
    @MainActor static var engineSettings: (() -> [String: JSONValue])?

    /// Answer the open `Ask`: the picked labels and/or the user's own words. Neither dismisses it.
    func answer(question choices: [String], other: String? = nil) {
        guard let q = question else { return }
        let other = other?.trimmingCharacters(in: .whitespacesAndNewlines)
        link?.send(.answer(id: q.id, choices: choices, other: other?.isEmpty == false ? other : nil))
        question = nil
    }

    /// Answer the pending MCP elicitation.
    func elicit(_ action: String, content: JSONValue? = nil) {
        guard let e = elicitation else { return }
        link?.send(.elicit(id: e.id, action: action, content: content))
        elicitation = nil
    }

    /// An MCP App calling a tool on its server; `reply` gets the `CallToolResult` or an error.
    func callAppTool(server: String, tool: String, arguments: JSONValue, reply: @escaping (JSONValue?, String?) -> Void) {
        guard let link else { return reply(nil, "the engine isn't running") }
        let id = UUID().uuidString
        appCalls[id] = reply
        link.send(.appCall(id: id, server: server, tool: tool, arguments: arguments))
    }

    /// Name the session (the engine records it).
    func rename(_ title: String) {
        link?.send(.setTitle(title))
        self.title = title
    }

    /// Stop one subagent; the turn goes on with what it found so far.
    func stopSubagent(_ item: String) {
        link?.send(.stopSubagent(id: item))
        guard itemAt[item] != nil else { return }
        upsert(item) { $0.subagent?.stopping = true }
    }

    func setMode(_ mode: Mode) {
        link?.send(.setMode(mode))
        status?.mode = mode
    }

    func setModel(_ spec: String) {
        link?.send(.setModel(spec))
    }

    func compact() {
        busy = true
        link?.send(.compact(focus: nil))
    }

    /// The rescue for a context that overflowed and couldn't be compacted: start a new
    /// session carried forward from this one. The op goes to the engine (it logs the ask);
    /// the client that knows how to carry forward — the Mac's `SessionBroker`, installed as
    /// `Conversation.rescues` — starts the session with this one's structured summary as its
    /// opening context and answers with `rescueAnswered`.
    func startCarriedForward() {
        guard overflowRescue else { return }
        let id = sessionID ?? ""
        link?.send(.continueSession(from: id, why: "the context overflowed and compaction failed"))
        if let rescue = Self.rescues {
            rescue(self, id)
        } else {
            rescueAnswered(from: "no session host (this build can't start sessions)", started: false)
        }
    }

    /// The broker's answer to the rescue op: the carried-forward session is open (`from` is
    /// its id), or why it couldn't be. One line either way; the old session is done.
    func rescueAnswered(from: String, started: Bool) {
        guard overflowRescue else { return }
        overflowRescue = false
        note(started
             ? "carried forward into a new session (\(from))"
             : "couldn't start a carried-forward session: \(from)", warning: !started)
    }

    /// Carries out a rescue's carried-forward start (the Mac's `SessionBroker`); it answers by
    /// calling `rescueAnswered` on the conversation. Without one, the rescue line stays.
    @ObservationIgnored static var rescues: ((Conversation, String) -> Void)?

    /// Let the engine go. `reason` is logged with its exit (pane closed, background idle…).
    func stop(reason: String = "unspecified") {
        stopping = true
        link?.stop(reason: reason)
    }

    /// The engine exited on its own (a test simulating a dead engine calls this directly;
    /// a live link gets it from the link ending).
    func engineExited(_ why: String) {
        guard failure == nil else { return }
        failure = why
        busy = false
        if progress != nil { progress = nil }
    }

    /// Answer a `sessionRequest`.
    func replySession(_ id: String, result: JSONValue? = nil, error: String? = nil) {
        link?.send(.sessionReply(id: id, result: result, error: error))
    }

    /// A status-only message from another session: the engine records it as read and keeps it
    /// for the next turn; no turn starts, so nothing waits on it here.
    func inform(from: String, name: String, message: String) {
        link?.send(.inform(from: from, fromName: name, message: message))
    }

    /// A message from another session: the engine queues it and runs it as a turn.
    func deliver(from: String, name: String, message: String) {
        pendingDeliveries += 1
        pendingMessages.append(SessionMessage(from: from, name: name, body: message))
        link?.send(.deliver(from: from, fromName: name, message: message))
    }

    /// Nothing running, nothing waiting, nothing on its way: the engine has started up, the
    /// history is in, no turn is open, nothing is queued here or in the engine's inbox, no
    /// interrupted turn is waiting to continue, no background work is running in the engine,
    /// and nothing waits on the user. Only then may an engine nobody's looking at be let go
    /// (an `idle` alone isn't enough: one follows every op, the startup, a rename, a mode
    /// change, as well as a turn's end).
    var settled: Bool {
        sawFirstIdle && !replaying && !busy && !continuePending
            && queue.isEmpty && pendingDeliveries == 0 && backgroundRunning == 0
            && (turns.last?.finished ?? true)
            && permission == nil && question == nil && elicitation == nil
    }

    /// Has a running engine (not stopped, not failed).
    var isLive: Bool { link != nil && failure == nil && !stopping }

    /// The engine behind the link is still there. What "Working…" requires: never show it
    /// for a turn whose engine has already exited.
    var engineAlive: Bool { isLive && (link?.isAlive ?? false) }

    /// Send the engine an op directly (a title from the Mac's on-device model, say).
    func send(_ op: Op) {
        link?.send(op)
    }

    /// Force-kill the engine: an app update's drain deadline passed without an ack. Its turn
    /// stays open in the log — the crash shape the resume path picks up. `reason` lands in
    /// the engine log's `exit:` line.
    func forceKillEngine(reason: String) {
        link?.forceKill(reason: reason)
    }

    /// Returns once a reopened session's history is in (or its newest rows), or after `limit`
    /// if that's slow.
    func loaded(within limit: Duration) async {
        let deadline = ContinuousClock.now + limit
        while !showable, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: - Events

    /// A reopened session's history arrives as a burst of events. Held until it's all here and
    /// then folded in at once, it shows up whole, scrolled to the end, instead of building up
    /// turn by turn with the empty page and a spinner before it.
    private func handle(_ env: Envelope?) {
        guard replaying else { return apply(env) }
        if let env, !env.event.isSynced {
            held.append(env)
            return
        }
        let events = held
        held = []
        Motion.cut {
            events.forEach(apply)
            // Exited before the history came: show what did, then why.
            if env == nil { replaying = false }
            apply(env)
        }
    }

    private func apply(_ env: Envelope?) {
        #if DEBUG
        // Observed by SwiftUI: a write off the main thread corrupts its graph (see
        // docs/design/attributegraph-corruption.md). The compiler checks @MainActor; this
        // catches what slips past it (ObjC callbacks, @preconcurrency, unchecked Sendable).
        dispatchPrecondition(condition: .onQueue(.main))
        #endif
        guard let env else {
            if !stopping {
                failure = link?.endDescription ?? "The frog engine exited."
                onExit?()
            }
            // Whatever its inbox held, and its background work, went with it.
            pendingDeliveries = 0
            pendingMessages.removeAll()
            queuedEvents.removeAll()
            backgroundRunning = 0
            busy = false
            if progress != nil { progress = nil }
            stopWatchdog()
            return
        }
        // Anything else lands after the text streamed before it.
        if case .itemDelta(let id, let delta) = env.event, link != nil, !replaying, delta.isText {
            lastSeq = max(lastSeq, env.seq)
            lastEventAt = .now
            pendingDeltas.append((id, delta))
            scheduleDeltaFlush()
            return
        }
        flushDeltas()
        lastSeq = max(lastSeq, env.seq)
        lastEventAt = .now
        if sessionID != env.session {
            sessionID = env.session
            panes.sessionDir = URL.homeDirectory
                .appending(path: ".local/share/frog/sessions/\(env.session)")
            onSessionChange?()
            sessionChanged?()
        }
        defer { reportLive() }
        // The turn line's timeline takes a few events (never the deltas), after they're applied.
        defer { recordTimeline(env) }
        switch env.event {
        case .turnStarted(let n, let input, let images, let more):
            next = nil
            let at = Date(timeIntervalSince1970: Double(env.created) / 1000)
            if turns.contains(where: { $0.number == n }) {
                // Seen already (a replay or reconnect re-sent it): appending would duplicate it,
                // and a local echo of the same input is that turn too.
                turns.removeAll { $0.number == nil && !$0.finished && $0.input == input }
            } else if let i = turns.lastIndex(where: { $0.number == nil && !$0.finished && $0.input == input }) {
                turns[i].number = n
                turns[i].startedAt = at
            } else {
                turns.append(TurnState(number: n, input: input, images: images, more: more, startedAt: at))
            }
            panes.currentTurn = n
            // A new cloud session's first turn: the start's row hands over to the turn's own,
            // the same row, once it has shown "Thinking" (no more than one change per 1.2 s).
            if !replaying, let s = start, s.handedAt == nil {
                s.handOver(to: Verbs.Live.thinking, at: .now)
                let wait = s.settleDelay(after: .now)
                Task { [weak self, weak s] in
                    try? await Task.sleep(for: .seconds(wait))
                    guard let self, let s, self.start === s else { return }
                    self.start = nil
                }
            }
            // A delivered turn takes every message waiting in the engine's inbox (the first as
            // its input, the rest as `more`).
            // A wake turn takes the messages queued behind it too, as `more`.
            let taken = ([input] + more.map(\.text)).filter { $0.hasPrefix("<session-message ") }.count
            if !replaying, taken > 0 {
                pendingDeliveries = max(0, pendingDeliveries - taken)
                pendingMessages.removeFirst(min(taken, pendingMessages.count))
            }
            if !replaying { userStopped = false }
            pulse.start(turn: n)
            // A replayed turn ran long ago — unless it's still open, when another frog
            // process is running it and `synced` will show it as busy here too.
            if replaying {
                replayedOpenTurn = true
            } else {
                busy = true
            }
        case .turnEnded(let n, let reason, let usage):
            replayedOpenTurn = false
            if let i = turns.lastIndex(where: { $0.number == n }) {
                for index in turns[i].items.indices { turns[i].items[index].imagePreview = nil }
                turns[i].end = reason
                turns[i].usage = usage
                turns[i].endedAt = Date(timeIntervalSince1970: Double(env.created) / 1000)
                if isNews(env) {
                    turnsDone += 1
                    changesVersion += 1
                    celebrate()
                    if case .complete = reason { FrogSounds.shared.play(.ribbit) }
                    Conversation.effects?.turnEnded(self, turn: turns[i])
                }
            }
            if progress != nil { progress = nil }
            if presentPreview != nil { presentPreview = nil }
            // Replayed turns are old news; the sidebar hears once, when the history is in.
            if !replaying { onSessionChange?() }
        case .itemStarted(let id, let kind):
            if presentPreview != nil { presentPreview = nil }
            let at = Date(timeIntervalSince1970: Double(env.created) / 1000)
            upsert(id) { item in
                item.kind = Self.kind(kind)
                if item.startedAt == nil { item.startedAt = at }
            }
        case .itemDelta(let id, let delta):
            // Tokens arriving now (not a history being read in) keep the live row's dot breathing.
            if !replaying {
                switch delta {
                case .text, .reasoning: pulse.tick(at: Date(timeIntervalSince1970: Double(env.created) / 1000))
                default: break
                }
            }
            if case .text(let t) = delta, appendLive(id, t) {
                if progress != nil { progress = nil }
                return
            }
            upsert(id) { item in
                switch delta {
                case .text(let t): item.text += t
                case .reasoning(let t, let thought): item.text += t; item.think(thought)
                case .output(let t): item.output += t
                case .imagePreview(let image, _, _, _): item.imagePreview = image
                }
            }
            if progress != nil { progress = nil }
        case .itemCompleted(let id, let item):
            let at = Date(timeIntervalSince1970: Double(env.created) / 1000)
            upsert(id) { state in
                state.imagePreview = nil
                state.done = true
                state.endedAt = at
                state.needsPermission = false
                switch item {
                case .message(let t):
                    state.kind = .message
                    state.text = t
                case .reasoning(let t, let meta):
                    state.kind = .reasoning
                    state.text = t
                    state.thoughts = meta.thoughts ?? []
                    state.thinkMs = meta.thinkMs
                case .toolCall(let r):
                    state.kind = .tool(name: r.name, arg: r.arg)
                    state.result = r
                    if state.subagent?.endedAt == nil { state.subagent?.endedAt = Date() }
                }
            }
            if case .reasoning(_, let meta) = item { settleThought(id, thinkMs: meta.thinkMs, completed: at) }
            if case .toolCall = item, isNews(env) { stepsDone += 1 }
            changesVersion += 1
        case .outputTokens(let turn, let output, let soFar, let slow, let cached):
            pulse.tokens(turn: turn, output: output, soFar: soFar, slow: slow, cached: cached)
        case .customizeApplied(let item, let undo, let card):
            // On the Customize call that made it; one this conversation never saw gets a row.
            upsert(item) { state in
                if case .message = state.kind, state.text.isEmpty { state.kind = .tool(name: "Customize", arg: card.title) }
                state.done = true
                state.applied = CustomizeApplied(undo: undo, card: card)
            }
        case .noted(let note):
            if let t = turns.lastIndex(where: { $0.number == note.turn }) ?? turns.indices.last {
                turns[t].noted = NotedState(note: note)
            }
        case .usedNotes(let turn, _, let notes):
            if !notes.isEmpty, let t = turns.lastIndex(where: { $0.number == turn }) ?? turns.indices.last {
                turns[t].usedNotes = notes
            }
        case .customizeUndone(let undo, let ok, let message):
            for t in turns.indices where turns[t].noted?.note.undo == undo {
                turns[t].noted?.undone = .init(ok: ok, message: message)
            }
            for t in turns.indices {
                if let i = turns[t].items.firstIndex(where: { $0.applied?.undo == undo }) {
                    turns[t].items[i].applied?.undone = .init(ok: ok, message: message)
                }
            }
        case .settingChange(let id, let value, let client):
            // Live only by the engine's word; a replay that carried one still changes nothing.
            // A change for another attached app (typed there) is that app's to apply.
            if !replaying, client == nil || client == Op.clientID { Conversation.applySetting?(id, value) }
        case .itemGisted(let item, let gist):
            // A finished call's one-line summary, from the engine's side-model. It lands on the
            // row itself, so it survives a replay and a reload: nothing is cached here.
            upsert(item) { $0.gist = gist.isEmpty ? nil : gist }
        case .nextSuggested(_, let text, let act):
            // Live only: a replay never brings back a suggestion for a turn long gone.
            if isNews(env), !text.isEmpty { next = Next(text: text, act: act) }
        case .notify(let title, let body, let urgency):
            // The model asked for the person's attention (its `Notify` tool). Live only, so a
            // reopened session never re-alerts for something that happened hours ago.
            if isNews(env), !body.isEmpty {
                Conversation.effects?.notified(self, NotifyNote(title: title, body: body, urgency: urgency))
            }
        case .chapterTitled(let n, let title):
            // The model's name for the chapter starting at turn `n`: the rail shows it over
            // its heuristic one (which it showed meanwhile).
            if !title.isEmpty, let i = turns.lastIndex(where: { $0.number == n }), turns[i].chapterTitle != title {
                turns[i].chapterTitle = title
                TurnState.chapterTitles += 1
            }
        case .itemsDiscarded(let ids):
            // A retried model call streamed a partial reply before the stream failed; drop it
            // so the re-run starts clean.
            if let i = turns.lastIndex(where: { !$0.finished }) {
                turns[i].items.removeAll { ids.contains($0.id) }
            }
            for id in ids { itemAt[id] = nil }
            if presentPreview != nil { presentPreview = nil }
        case .permissionRequest(let req):
            permission = req
            permissionAt = Date(timeIntervalSince1970: Double(env.created) / 1000)
            if isNews(env) {
                FrogSounds.shared.play(.drip)
                Conversation.effects?.asked(self, req)
                Conversation.permissionRequests?(self, req)
            }
            // A background agent's request names its job, not an item of the turn.
            if itemAt[req.item] != nil { upsert(req.item) { $0.needsPermission = true } }
            if progress != nil { progress = nil }
        case .permissionResolved:
            // An agent goes on working once answered: it isn't waiting on you any more.
            if let item = permission?.item, itemAt[item] != nil {
                upsert(item) { state in
                    if case .tool("Task", _) = state.kind { state.needsPermission = false }
                }
            }
            permission = nil
        case .elicitation(let e):
            elicitation = e
            if progress != nil { progress = nil }
        case .elicitationDone(let id):
            if elicitation?.id == id { elicitation = nil }
        case .question(let q):
            question = q
            questionAt = Date(timeIntervalSince1970: Double(env.created) / 1000)
            if isNews(env) { FrogSounds.shared.play(.drip) }
            if progress != nil { progress = nil }
        case .questionResolved(let id, _, _):
            if question?.id == id { question = nil }
        case .toolProgress(let id, let p):
            upsert(id) { $0.progress = p }
        case .autoApproved(let item, let reason):
            upsert(item) { $0.autoReason = reason }
        case .egressBlocked(let host, _, _, let tool, let command, let enforced):
            // The tripwire: a row in the transcript, warning-styled when it was blocked.
            note(Self.egressNotice(host: host, tool: tool, command: command, enforced: enforced), warning: enforced)
        case .egressWidened(let item, let tool, let command, let hosts, let sandboxLeft):
            // Yolo ran a call that widened the fence. Leaving the sandbox restates a property
            // of the call itself, so it rides the call's own row as a tag — a second notice
            // row rendered the transcript twice for one push. The hosts grant keeps its quiet
            // row: which hosts got allowed is a fence state (it outlives the turn) the row
            // can't show, and an info notice is a log line here, never a row.
            if sandboxLeft {
                upsert(item) { $0.sandboxEscaped = true }
            } else if let line = Self.widenedNotice(tool: tool, command: command, hosts: hosts, sandboxLeft: false) {
                note(line, warning: false)
            }
        case .permissionDecision:
            // Bookkeeping for the ask rate; nothing to show.
            break
        case .subagent(let item, let inner):
            // A background agent's events name its job (`task-N`), which has no item in the
            // parent's turn: they fold into its own run. (Upserting would add a message item
            // that never finishes, and the pill would read "Writing the answer".)
            // Steps only: its rows say what it's doing, never its text, so deltas and status
            // don't rebuild them.
            guard itemAt[item] != nil else {
                switch inner {
                case .itemStarted, .itemCompleted, .itemsDiscarded:
                    agentRuns[item, default: SubagentRun(startedAt: jobs[item]?.startedAt ?? at(env))].apply(inner)
                default: break
                }
                break
            }
            upsert(item) { state in
                // Started when its Task did (a replay's clock would be now, not then).
                if state.subagent == nil { state.subagent = SubagentRun(startedAt: state.startedAt ?? at(env)) }
                state.subagent?.apply(inner)
            }
            if progress != nil { progress = nil }
        case .appResult(let id, let result, let error):
            appCalls.removeValue(forKey: id)?(result, error)
        case .progress(let update):
            if progress != update { progressSince = Date() }
            progress = update
        case .presentPreview(let p):
            presentPreview = p
        case .notice(let level, let message):
            // Warnings and command answers belong in the transcript; other info is transient.
            if awaitingCommand {
                awaitingCommand = false
                note(message, warning: level == "warn")
            } else if message.hasPrefix("frog api unavailable (") && message.contains(" — continuing on ") {
                fallbackNotice = message
            } else if level == "warn" { note(message, warning: true) } else if let plain = Self.plainNotice(message) {
                show(plain)
            } else {
                // Diagnostics ("context window: … auto-compacting past …") are for the log.
                NSLog("frog engine notice: %@", message)
            }
        case .error(let e):
            // A plain line in the transcript; the raw provider body goes to the log.
            NSLog("frog engine error: %@", e.detail)
            note(e.description, warning: true)
        case .compactionFailed:
            // The raw provider payload is in the engine log, never here: one line and a way
            // out. The rescue action (the banner's button) sends the op.
            overflowRescue = true
        case .compacted(let before, let after, let kept):
            carriedForward = kept
            note("Summarized the conversation to save context (\(before.tokens) → \(after.tokens) tokens)", warning: false)
        case .billingLimit(let b):
            // The transition to credit: one calm line in the turn (never a provider dump).
            // The hard out-of-credit case has no event — it arrives as the turn's end reason.
            note(b.line, warning: false)
        case .contextPruned(let n, let before, let after):
            note("Trimmed \(n) old tool result\(n == 1 ? "" : "s") to save context (\(before.tokens) → \(after.tokens) tokens)", warning: false)
        case .drained:
            // The engine's ack for an update drain (steps done, jobs stopped); the update
            // coordinator reads it through the drain's wait below, nothing to fold here.
            break
        case .status(let s):
            // Written only when it changed: every view of it rebuilds on a write.
            if status != s { status = s }
        case .mcpServers(let report):
            if mcpServers != report { mcpServers = report }
        case .mcpSignedIn(let server, _):
            note("Signed in to \(server).", warning: false)
        case .mcpSignedOut(let server, let error):
            // A decline is the person's own click, so it's quiet; a failed flow says why.
            if let error { note("Couldn't sign in to \(server): \(error)", warning: true) }
        case .background(let running):
            backgroundRunning = running
        case .backgroundStarted(let id, let kind, let label, let log):
            jobs[id] = BackgroundJob(id: id, kind: kind, label: label, log: log)
            // A background agent's row groups with the turn that started it, and counts its time.
            if kind == "task" {
                jobs[id]?.turn = turns.last?.number
                jobs[id]?.startedAt = at(env)
            }
        case .backgroundDone(let id, let kind, let status, let summary):
            jobs[id, default: BackgroundJob(id: id, kind: kind, label: "")].status = status
            if kind == "task" {
                if status != "done" { jobs[id]?.head = agentFailureHead(summary) }
                agentRuns[id]?.endedAt = at(env)
            }
        case .backgroundProgress:
            break
        case .queuedEvents(let items):
            // Live only: a replayed log has no queue.
            if !replaying { queuedEvents = items }
        case .wakesDelivered(let n, let wakes):
            // Appended: a turn can get wakes twice — the batch it opened with, and any that
            // ended while it ran (the engine appends those to its history mid-turn).
            if let i = turns.lastIndex(where: { $0.number == n }) {
                turns[i].wakes += wakes
            }
        case .synced:
            replaying = false
            // A turn the history ended in the middle of is running in another frog process:
            // show it working, exactly like a turn started here. The events keep streaming
            // in, and its `turn_ended` clears `busy` like any local one.
            if replayedOpenTurn {
                replayedOpenTurn = false
                busy = true
            }
            if let (text, warning) = pendingFlash {
                note(text, warning: warning)
                pendingFlash = nil
            }
            onSessionChange?()
            // Sent while the history loaded: it goes now (the engine takes it once started).
            if !busy, flushContinue() {
            } else if !busy, !queue.isEmpty {
                flushQueue()
            }
        case .idle:
            if !sawFirstIdle {
                sawFirstIdle = true
                // A reopened conversation's engine finished starting up with a message already
                // waiting for it: that turn is next, so it stays busy. A followed session's
                // follower idles only when no turn is open, or once the worker's turn has
                // ended — either way there's nothing to stay busy for.
                if replayOnStart, busy, turns.last?.finished == false { return }
            }
            // A new cloud session's link idles once caught up, before the sandbox has booted:
            // its first message is still on its way to the engine, so it stays busy.
            if let s = start, s.handedAt == nil, !s.failed, turns.last?.number == nil, turns.last?.finished == false { return }
            busy = false
            awaitingCommand = false
            if progress != nil { progress = nil }
            permission = nil
            elicitation = nil
            question = nil
            // While the history loads, what's queued waits for it (see `.synced`).
            if !replaying, flushContinue() {
            } else if !replaying, !queue.isEmpty {
                flushQueue()
            }
        case .titled(let t):
            title = t
            onSessionChange?()
            sessionChanged?()
            if !replaying { Conversation.effects?.titled(self) }
        case .prs(let list):
            prs = list
        case .folderChanged(let cwd):
            let url = URL(fileURLWithPath: cwd)
            let here = folder.resolvingSymlinksInPath().standardizedFileURL.path
            movedTo = url.resolvingSymlinksInPath().standardizedFileURL.path == here ? nil : url
        case .paneNotice(_, let level, let message):
            note(message, warning: level != "info")
        case .paneOpened, .paneScreen, .paneClosed, .paneRequest, .paneCheckpoint:
            panes.apply(env.event)
        case .sessionRequest(let r):
            if let handler = Self.sessionRequests {
                handler(self, r)
            } else {
                replySession(r.id, error: "This app can't reach other sessions.")
            }
        case .modelChanged, .modeChanged, .unknown:
            break
        }
    }

    /// Tell the sidebar whether this conversation is running or waiting on the user.
    private func scheduleDeltaFlush() {
        guard deltaFlush == nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.flushDeltas() }
        deltaFlush = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 30, execute: work)
    }

    /// Fold in the streamed text: consecutive deltas to one item, of one kind, as one write.
    private func flushDeltas() {
        deltaFlush?.cancel()
        deltaFlush = nil
        guard !pendingDeltas.isEmpty else { return }
        let deltas = pendingDeltas
        pendingDeltas = []
        var merged: [(id: String, delta: Delta)] = []
        for d in deltas {
            if let last = merged.last, last.id == d.id, let joined = last.delta.joined(d.delta) {
                merged[merged.count - 1].delta = joined
            } else {
                merged.append(d)
            }
        }
        for d in merged {
            switch d.delta {
            case .text, .reasoning: pulse.tick()
            default: break
            }
            if case .text(let t) = d.delta, appendLive(d.id, t) { continue }
            upsert(d.id) { item in
                switch d.delta {
                case .text(let t): item.text += t
                case .reasoning(let t, let thought): item.text += t; item.think(thought)
                case .output(let t): item.output += t
                case .imagePreview: break
                }
            }
        }
        if progress != nil { progress = nil }
        reportLive()
    }

    private func reportLive() {
        guard let id = sessionID, !replaying else { return }
        _ = id
        let running = turns.last.map { !$0.finished } ?? false
        Conversation.effects?.live(self, running: running && busy, waiting: permission != nil || elicitation != nil || question != nil)
        // A busy conversation watches its engine: one that's gone (or goes quiet so long it
        // must have died mid-turn) reconciles from the session log, so its window never
        // shows "Working…" for a turn that already ended.
        if busy { startWatchdog() } else { stopWatchdog() }
    }

    /// The step in hand, in the transcript's words ("Reading Sidebar.swift…"), while the last
    /// turn runs; nil when it isn't running or it's waiting on the user. For lists that watch
    /// this conversation without showing it (the sidebar's chief tile, the phone).
    var liveActivity: String? {
        guard busy, let last = turns.last, !last.finished else { return nil }
        guard permission == nil, elicitation == nil, question == nil else { return nil }
        if let current = last.items.last(where: { !$0.done && $0.kind != .message }) {
            if case .tool("Task", _) = current.kind {
                // The subagent's own activity ("Reading main.rs"), so lists that watch this
                // conversation don't show a bare "Here: <folder>" while it works (also after
                // an approval it asked for: its item's flag outlives the prompt).
                return "Subagent: \(current.subagent?.activity ?? "Starting")"
            }
            if current.needsPermission { return nil }
            if case .tool(let name, _) = current.kind, name == "Diagram" || name == "Visualize" { return nil }
            return ActivityWords.now(current)
        }
        if let m = last.items.last, m.kind == .message, !m.done, !m.text.isEmpty { return "Writing…" }
        if let p = progress, p.label != "thinking", !p.label.isEmpty {
            let s = p.label.prefix(1).uppercased() + p.label.dropFirst()
            return s.hasSuffix("…") ? String(s) : s + "…"
        }
        return "Thinking…"
    }

    /// `summary` for a turn that finished; nil while one runs, for lists that only speak when
    /// there's something to read.
    static func summaryIfEnded(_ turn: TurnState) -> String? {
        guard turn.finished else { return nil }
        return summary(turn)
    }

    /// Starts the reconciliation watch, if it isn't running.
    private func startWatchdog() {
        guard watchdog == nil else { return }
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard let self, !Task.isCancelled else { return }
                guard self.busy, !self.replaying else { return self.stopWatchdog() }
                // Quiet for two minutes with a live engine is a long think (compaction, a slow
                // model): trust it. A dead one, or quiet for half an hour, is on its own.
                let quiet = Date.now.timeIntervalSince(self.lastEventAt)
                if self.link?.isAlive == true && quiet < 120 { continue }
                await self.reconcile()
                return
            }
        }
    }

    private func stopWatchdog() {
        watchdog?.cancel()
        watchdog = nil
    }

    /// Re-derive this conversation's state from the session log: the durable events after the
    /// last one seen, applied as if the engine had sent them (a `turn_ended` clears busy, an
    /// `idle` settles everything). Does nothing when the log can't be read.
    func reconcile() async {
        guard let id = sessionID, let read = Self.logReader else { return }
        let after = lastSeq
        let events = await read(id, after)
        guard !events.isEmpty else {
            // Nothing new was logged. With the engine gone that means the turn it was on
            // never finished: it's over either way.
            if link?.isAlive != true { busy = false; if progress != nil { progress = nil } }
            return
        }
        Motion.cut { events.forEach { self.ingest($0) } }
        if let last = events.last, case .turnEnded = last.event {
            busy = false
            if progress != nil { progress = nil }
        }
        reportLive()
    }

    /// One line for a notification: the start of the answer, or how the turn ended.
    static func summary(_ turn: TurnState) -> String {
        switch turn.end {
        case .cancelled: return "Interrupted"
        case .suspended: return "Suspended for app update"
        case .error(let e): return e.description
        case .looping: return "Stopped: the model kept making tool calls that couldn't help"
        case .stepLimit: return "Stopped at the step limit"
        case .blockedOnApproval(let denial): return "Stopped: retried a call that was already denied (\(denial))"
        case .billingLimit: return "Stopped: out of credit"
        default:
            let answer = turn.items.last { $0.kind == .message }?.text ?? ""
            let line = answer.split(separator: "\n").first.map(String.init) ?? "Done"
            return line.count > 140 ? String(line.prefix(140)) + "…" : line
        }
    }

    private static func kind(_ k: ItemKind) -> ItemState.Kind {
        switch k {
        case .message: .message
        case .reasoning: .reasoning
        case .toolCall(let name, let arg): .tool(name: name, arg: arg)
        }
    }

    /// Where each item is (turn, then item index), so an event finds its row without scanning:
    /// a scan copies every item it passes, and a reopened session's history folds an event per
    /// row, quadratic in its length. Every upserted item is in it, so an id that isn't is new;
    /// the place is a hint, checked on use (a discarded item shifts the ones after it).
    @ObservationIgnored private var itemAt: [String: (turn: Int, item: Int)] = [:]

    /// When the engine sent it.
    private func at(_ env: Envelope) -> Date {
        Date(timeIntervalSince1970: Double(env.created) / 1000)
    }

    /// Update the item with this id, creating it in the current turn if needed.
    /// Off only for the perf probe's before/after (`PerfProbeTests.testStreamProfile`).
    @ObservationIgnored nonisolated(unsafe) static var streamsLive = true

    /// A streamed answer's text, appended without touching `turns` when nothing the
    /// transcript's structure reads changes (see `LiveText`). False when the item isn't a
    /// running message already in `turns`, or when the append is one the structure must see;
    /// then the caller writes through `upsert`, which also starts the live buffer.
    /// A think finished: how long it thought (see `ItemState.thoughtMs`). Items are kept in the
    /// order they started, so the first message or tool call after it in its turn is the answer
    /// it led to; one that starts later still can only be later than its completion.
    private func settleThought(_ id: String, thinkMs: UInt64?, completed: Date) {
        guard let (ti, ii) = itemAt[id], turns.indices.contains(ti), turns[ti].items.indices.contains(ii),
              let start = turns[ti].items[ii].startedAt else { return }
        var end = completed
        if let thinkMs {
            end = min(start.addingTimeInterval(Double(thinkMs) / 1000), completed)
        } else if let next = turns[ti].items[(ii + 1)...].first(where: { item in
            if case .tool = item.kind { return item.startedAt != nil }
            return item.kind == .message && item.startedAt != nil
        }), let at = next.startedAt {
            end = min(at, completed)
        }
        turns[ti].items[ii].thoughtMs = UInt64(max(0, (end.timeIntervalSince(start) * 1000).rounded()))
    }

    private func recordTimeline(_ env: Envelope) {
        switch env.event {
        case .turnStarted(let n, _, _, _):
            guard let i = turns.lastIndex(where: { $0.number == n }) else { return }
            turns[i].timeline.record(env)
        case .turnEnded(let n, _, _):
            guard let i = turns.lastIndex(where: { $0.number == n }) else { return }
            turns[i].timeline.record(env)
        case .itemStarted, .itemCompleted, .permissionResolved, .questionResolved, .itemsDiscarded:
            guard let i = turns.indices.last else { return }
            turns[i].timeline.record(env)
        default:
            return
        }
    }

    private func appendLive(_ id: String, _ t: String) -> Bool {
        guard Self.streamsLive else { return false }
        guard let (ti, ii) = itemAt[id], turns.indices.contains(ti), turns[ti].items.indices.contains(ii) else { return false }
        let item = turns[ti].items[ii]
        guard item.id == id, item.kind == .message, !item.done, let live = item.live, !live.blank else {
            guard item.id == id, item.kind == .message, !item.done else { return false }
            upsert(id) { _ = $0.appendStreamed(t) }
            return true
        }
        live.append(t)
        return true
    }

    private func upsert(_ id: String, _ update: (inout ItemState) -> Void) {
        if let (t, i) = itemAt[id] {
            if turns.indices.contains(t), turns[t].items.indices.contains(i), turns[t].items[i].id == id {
                update(&turns[t].items[i])
                return
            }
            // Moved: find it the slow way.
            for t in turns.indices.reversed() {
                if let i = turns[t].items.indices.first(where: { turns[t].items[$0].id == id }) {
                    itemAt[id] = (t, i)
                    update(&turns[t].items[i])
                    return
                }
            }
        }
        if turns.isEmpty {
            turns.append(TurnState(number: nil, input: ""))
        }
        var item = ItemState(id: id, kind: .message)
        update(&item)
        itemAt[id] = (turns.count - 1, turns[turns.count - 1].items.count)
        turns[turns.count - 1].items.append(item)
    }

    /// An info notice in plain words, if it's one a person should see or act on; nil for the
    /// engine's diagnostics, which never reach the composer.
    nonisolated static func plainNotice(_ message: String) -> String? {
        let m = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if m.hasPrefix("Network allow-list:") { return m }
        if m == "started a new conversation" { return "Started a new conversation" }
        // A model call being retried, and Frog Cloud's stand-in answering for a busy model:
        // already words (model_policy.rs `retrying_line`, call.rs), and worth seeing.
        if m.hasSuffix(" — retrying") || m.contains(" is answering for now.") { return m }
        return nil
    }

    /// A quiet line above the composer for a few seconds (`toast`), from the app: a
    /// `frog://new` link whose model couldn't be used.
    func notice(_ text: String) {
        show(text)
    }

    private func show(_ text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    func dismissFallbackNotice() {
        fallbackNotice = nil
    }

    /// Show a one-off notice in the transcript (e.g. after a rewind).
    func flash(_ text: String, warning: Bool = false) {
        pendingFlash = (text, warning)
        if !turns.isEmpty { note(text, warning: warning); pendingFlash = nil }
    }

    /// The transcript row for an `egress_blocked` event.
    nonisolated static func egressNotice(host: String, tool: String, command: String, enforced: Bool) -> String {
        let what = command.isEmpty ? tool : "\(tool): `\(command)`"
        return enforced
            ? "Blocked a connection to \(host): it isn't on this session's network allow-list (\(what))."
            : "A command reached \(host), which isn't on the network allow-list (\(what))."
    }

    /// The transcript row for an `egress_widened` event that granted hosts: yolo ran what
    /// another mode would have carded, and the hosts it named are now allowed for the
    /// session. One quiet line, never a warning. A sandbox-leaving call gets no row — its
    /// fact rides the call's own row as a tag.
    nonisolated static func widenedNotice(tool: String, command: String, hosts: [String], sandboxLeft: Bool) -> String? {
        guard !sandboxLeft, !hosts.isEmpty else { return nil }
        let what = command.isEmpty ? tool : "`\(command)`"
        return "Yolo: \(what) reaches \(hosts.joined(separator: ", ")), now allowed for this session."
    }

    func note(_ text: String, warning: Bool) {
        // Before anything's been said there's no turn to attach it to: a status line, not an
        // empty "Worked" group.
        guard !turns.isEmpty else { return show(text) }
        let item = ItemState(id: UUID().uuidString, kind: .notice(warning: warning), text: text, done: true)
        turns[turns.count - 1].items.append(item)
    }
}

extension Conversation {
    /// What the frog's face shows for this conversation.
    var mood: FrogMood {
        if permission != nil || elicitation != nil || question != nil { return .waiting }
        if justFinished {
            if case .error? = turns.last?.end { return .sad }
            return .done
        }
        guard busy else { return .idle }
        guard let last = turns.last?.items.last(where: { if case .notice = $0.kind { false } else { true } }) else {
            return .thinking
        }
        switch last.kind {
        case .tool(let name, _) where !last.done:
            return ["Read", "Grep", "Glob", "CodeMap", "Docs", "Models", "WebFetch", "WebSearch", "Recall"].contains(name) ? .reading : .working
        case .message where !last.done: return .working
        default: return .thinking
        }
    }

    fileprivate func celebrate() {
        justFinished = true
        finishedTask?.cancel()
        finishedTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            self?.justFinished = false
        }
    }
}

extension UInt64 {
    /// 12345 → "12.3k"
    var tokens: String {
        self >= 1000 ? String(format: "%.1fk", Double(self) / 1000) : "\(self)"
    }
}

private extension Event {
    var isSynced: Bool {
        if case .synced = self { true } else { false }
    }
}

/// Whether what a composer sends is the person's own words (`Op.submit`'s `typed`). The field
/// can hold text nobody typed: the model's next-step suggestion accepted with Tab, a message
/// taken back out of the queue that went untyped (an app's prompt, a git Fix, a button's hidden
/// send). The composer keeps that text as the field's `untyped` origin; sent unedited it stays
/// untyped, and any edit makes it the person's (docs/customize-events.md).
enum ComposerTyped {
    /// `field`: what goes. `untyped`: the field's text as it was filled without the person
    /// typing it, if it was.
    static func sent(_ field: String, untyped: String?) -> Bool {
        guard let untyped else { return true }
        return field.trimmingCharacters(in: .whitespacesAndNewlines) != untyped.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
