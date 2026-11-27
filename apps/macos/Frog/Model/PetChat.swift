import AppKit
import Observation

/// The frog's own conversation: one plain chat that lasts. It is created the first time you
/// message the pet, resumed on every launch after that, pinned in the sidebar, and never
/// archived or deleted (`Library.isProtected`).
///
/// The pet owns it without a window. To keep one engine per session it follows the rules a
/// window does: it looks in `Library` for a conversation already open before starting one, and
/// what it starts goes into `SessionBroker`'s background set, so a window that opens the
/// session takes over this engine instead of spawning a second (which would only follow,
/// read-only).
@MainActor
@Observable
final class PetChat {
    /// What the chat beside the frog draws. Kept strongly: `Library` only holds weak refs.
    private(set) var conversation: Conversation?

    /// Starts an engine: resuming session `id`, or a fresh chat for nil. Injected so tests
    /// never spawn a real one.
    @ObservationIgnored var make: @MainActor (_ resume: String?) -> Conversation = PetChat.engine
    /// Whether session `id`'s log is still on disk (a resume fails without it).
    @ObservationIgnored var exists: @MainActor (String) -> Bool = SessionRegistry.logExists

    static let title = "frog"

    /// Settings › Models › The frog uses: a model just for the frog's conversation. Empty or
    /// unset follows `startingModel`'s usual rule.
    static let modelKey = "petModel"

    /// The model chosen for the frog in Settings, if one is.
    static func chosenModel(_ d: UserDefaults = .standard) -> String? {
        d.string(forKey: modelKey).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The model the frog's conversation starts on: the one chosen for the frog, else the one
    /// fixed for new conversations, else the one picked last, else frog's own default (nil),
    /// which tries a local model first. Never Apple Intelligence just because nothing has been
    /// picked, as a new window would: this conversation is meant to go on for months, and the
    /// on-device model's context is a few thousand tokens.
    static func startingModel(_ d: UserDefaults = .standard) -> String? {
        chosenModel(d) ?? Workspace.startingModel(d, apple: false)
    }

    static func engine(_ resume: String?) -> Conversation {
        if let resume {
            // A resumed conversation keeps the model it has, but a model or mode stored for it
            // while it was stopped (the frog's model changed in Settings, `SetSessionModel`)
            // applies now, once, as a window's resume does.
            let stored = Library.shared.takeStored(resume)
            let c = Conversation(folder: Frog.chatFolder,
                                 arguments: SessionBroker.resumeArguments(resume, chat: true), model: stored.model)
            SessionBroker.apply(stored, to: c)
            return c
        }
        let launch = Workspace.launch(companion, chat: true, model: startingModel())
        return Conversation(folder: Frog.chatFolder, arguments: launch.arguments, model: launch.model)
    }

    /// `--companion`: the frog does its work by starting other sessions (each in its own folder,
    /// with its own tools and permission mode), never by moving into a folder itself, and the
    /// engine tells it what it is. A flag rather than state the engine keeps, so it goes on
    /// every launch of this session, whoever starts the engine.
    static let companion = ["--companion"]

    /// The flags a resume of session `id` adds: `companion` for the pet's own session (a
    /// window or the broker may be the one reopening it), nothing for any other.
    static func flags(resuming id: String) -> [String] {
        Library.shared.isProtected(id) ? companion : []
    }

    /// The frog's model changed in Settings: its conversation moves to it, as `SetSessionModel`
    /// moves a session. Live (here or in a window), now; stopped, at its next start. Going back
    /// to "same as new conversations" leaves it on the model it has.
    func modelChanged(_ d: UserDefaults = .standard) {
        guard let model = Self.chosenModel(d), let id = session else { return }
        let open = [conversation, Library.shared.conversation(id)].compactMap { $0 }.first { $0.isLive }
        if let open { open.setModel(model) } else { Library.shared.setStoredModel(id, model) }
    }

    /// The pet's session id, once it has one.
    var session: String? { Library.shared.pet }

    /// Whether `id` is the pet's own conversation: its events are drawn in the chat beside the
    /// frog, so they never become pads.
    func owns(_ id: String?) -> Bool {
        guard let id else { return false }
        return id == session || id == conversation?.sessionID
    }

    /// A live conversation to talk to, starting an engine only if nothing has one: a window
    /// (or the phone) may already have the session open, and the broker stops an idle engine
    /// after a while, so this is resolved again whenever what we hold has gone.
    func live() -> Conversation {
        if let c = conversation, c.isLive { return c }
        if let id = session {
            if let open = Library.shared.conversation(id), open.isLive {
                conversation = open
                return open
            }
            if exists(id) {
                let c = make(id)
                register(c, as: id)
                conversation = c
                return c
            }
        }
        // First message ever (or its log is gone): a fresh chat. Its id arrives with the
        // engine's first event (`seen`).
        let c = make(nil)
        conversation = c
        return c
    }

    func send(_ text: String) {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return }
        live().submit(message, typed: true)
    }

    /// Show what's there without starting an engine: the conversation a window has open, if
    /// one does. (The history of a session nobody has open appears with the first message.)
    func peek() {
        guard conversation == nil, let id = session, let open = Library.shared.conversation(id) else { return }
        conversation = open
    }

    /// Every conversation's live events pass through here (`MacEffects.live`).
    /// - Ours, with its id now known and a turn begun: that session is the pet's from now on.
    /// - The pet's session, live in another conversation (a window opened it after ours was
    ///   stopped): draw that one, so the chat beside the frog is never a stale copy.
    func seen(_ c: Conversation) {
        guard let id = c.sessionID else { return }
        defer { keepTitle(c) }
        if c === conversation {
            guard session != id, !c.turns.isEmpty else { return }
            Library.shared.setPet(id)
            register(c, as: id)
            Library.shared.refresh()
        } else if id == session, c.isLive, conversation?.isLive != true {
            conversation = c
        }
    }

    /// The pet's conversation is always called "frog". The model can rename any session (its
    /// rename tool), and the titler names untitled ones after a turn; whatever lands, put the
    /// name back. Also mends a title that was changed before this rule existed, the first time
    /// the session is live. `rename` writes it to the log, so the sidebar follows.
    func keepTitle(_ c: Conversation) {
        // The saved pet id, not `owns`: a fresh chat has no turn yet and may never get one, and
        // naming it would leave a titled row in the sidebar for nothing.
        guard let id = c.sessionID, Library.shared.isProtected(id), c.title != Self.title else { return }
        c.rename(Self.title)
    }

    private func register(_ c: Conversation, as id: String) {
        SessionBroker.shared.track(c, as: id)
        Library.shared.adopt(id, conversation: c)
    }

    /// The pet was hidden: let go of the conversation. Its engine is the broker's to stop (it
    /// idles out), and a window showing it keeps it.
    func release() { conversation = nil }
}
