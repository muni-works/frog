import XCTest
@testable import Frog

/// The frog's own conversation: one session that is created once, reused wherever it is
/// already open, never archived or deleted, and kept off the pet's pads.
@MainActor
final class PetChatTests: XCTestCase {
    /// `Library.shared` persists to the host app's defaults (shared with every dev build), so
    /// put back a real pet session and real pins.
    private static let keys = ["petSession", "pinnedSessions", "archivedSessions", "sessionModels"]
    private var saved: [String: Any] = [:]
    private var made: [Conversation] = []

    override func setUpWithError() throws {
        try XCTSkipUnless(FeatureFlags.pet, "the pet is behind FeatureFlags.pet")
        saved = Self.keys.reduce(into: [:]) { d, k in d[k] = UserDefaults.standard.object(forKey: k) }
        Library.shared.clearPetForTesting()
    }

    override func tearDown() {
        for c in made { c.stop(reason: "test") }
        made = []
        boxes = []
        // A live "s" while it was the pet's reached the app's own pet chat (`MacEffects.live`).
        Pet.shared.chat.release()
        _ = SessionBroker.shared.adopt("s")
        Library.shared.setArchived("s", false)
        if Library.shared.pinned.contains("s") {
            Library.shared.clearPetForTesting()
            Library.shared.togglePin("s")
        }
        Library.shared.clearPetForTesting()
        for k in Self.keys {
            if let v = saved[k] { UserDefaults.standard.set(v, forKey: k) } else { UserDefaults.standard.removeObject(forKey: k) }
        }
        if let real = saved["petSession"] as? String { Library.shared.setPet(real) }
    }

    /// A chat whose engine is a recording link; `resumes` lists what it was asked to start.
    private func chat(resumes: inout [String?]) -> (PetChat, () -> QueueLink?) {
        let chat = PetChat()
        var last: QueueLink?
        let box = Box()
        chat.make = { [unowned self] resume in
            box.resumes.append(resume)
            let link = QueueLink()
            last = link
            let c = Conversation(folder: URL(fileURLWithPath: "/tmp/pet"), link: link, replay: false, session: resume)
            self.made.append(c)
            return c
        }
        chat.exists = { _ in true }
        boxes.append(box)
        _ = resumes
        return (chat, { last })
    }

    private final class Box { var resumes: [String?] = [] }
    private var boxes: [Box] = []

    func testTheFirstMessageStartsOneSessionAndItBecomesThePets() throws {
        var unused: [String?] = []
        let (chat, link) = chat(resumes: &unused)
        chat.send("   ")
        XCTAssertNil(chat.conversation, "nothing typed: no engine started")

        chat.send("hello")
        let c = try XCTUnwrap(chat.conversation)
        XCTAssertEqual(boxes[0].resumes.count, 1)
        XCTAssertNil(boxes[0].resumes[0], "a fresh chat, not a resume")
        XCTAssertNil(link()?.sent.last, "held until the engine is ready")
        try link()?.event(#""event":"idle""#)
        XCTAssertEqual(link()?.sent.last?["op"] as? String, "submit", "then sent")
        XCTAssertNil(Library.shared.pet, "not the pet's until its first turn begins")

        try link()?.event(#""event":"turn_started","turn":1,"input":"hello""#)
        chat.seen(c)
        XCTAssertEqual(Library.shared.pet, "s")
        XCTAssertTrue(Library.shared.pinned.contains("s"), "pinned: always in the sidebar")
        XCTAssertTrue(Library.shared.conversation("s") === c, "a window or the phone can find it")
        XCTAssertEqual(c.title, PetChat.title)
        XCTAssertTrue(chat.owns("s"))

        chat.send("again")
        XCTAssertEqual(boxes[0].resumes.count, 1, "the same conversation, no second engine")
    }

    func testItReusesAConversationThatIsAlreadyOpen() throws {
        var unused: [String?] = []
        let (first, link) = chat(resumes: &unused)
        first.send("hello")
        try link()?.event(#""event":"turn_started","turn":1,"input":"hello""#)
        let open = try XCTUnwrap(first.conversation)
        first.seen(open)

        // Another owner of the same session (the pet after a relaunch, with a window showing
        // it): it talks to the open conversation instead of starting an engine.
        let (second, _) = chat(resumes: &unused)
        second.peek()
        XCTAssertTrue(second.conversation === open, "peeking shows what's open, starting nothing")
        second.send("more")
        XCTAssertTrue(boxes[1].resumes.isEmpty)
    }

    func testItResumesItsSessionWhenNothingHasItOpen() {
        Library.shared.setPet("s")
        var unused: [String?] = []
        let (chat, _) = chat(resumes: &unused)
        chat.peek()
        XCTAssertNil(chat.conversation, "opening the chat alone starts no engine")
        chat.send("back")
        XCTAssertEqual(boxes[0].resumes, ["s"])
        XCTAssertNotNil(SessionBroker.shared.adopt("s"), "a window opening it adopts this engine")
    }

    func testThePetsSessionCannotBeArchivedDeletedOrUnpinned() {
        Library.shared.setPet("s")
        XCTAssertTrue(Library.shared.isProtected("s"))
        Library.shared.setArchived("s", true)
        XCTAssertFalse(Library.shared.archived.contains("s"))
        var trashed = 0
        Library.trash = { _ in trashed += 1 }
        defer { Library.trash = nil }
        Library.shared.delete("s")
        XCTAssertEqual(trashed, 0, "its log never goes to the Trash")
        Library.shared.togglePin("s")
        XCTAssertTrue(Library.shared.pinned.contains("s"))
        var forwarded = 0
        ArchiveNav.archive("s", from: nil) { _ in forwarded += 1 }
        XCTAssertFalse(Library.shared.archived.contains("s"))
        XCTAssertEqual(forwarded, 0)
        // Any other session still archives.
        Library.shared.setArchived("other-pet-test", true)
        XCTAssertTrue(Library.shared.archived.contains("other-pet-test"))
        Library.shared.setArchived("other-pet-test", false)
    }

    func testItsNameStaysFrog() async throws {
        let saved = Conversation.effects
        Conversation.effects = MacEffects.shared
        defer { Conversation.effects = saved }
        var unused: [String?] = []
        let (chat, link) = chat(resumes: &unused)
        chat.send("bonjour")
        try link()?.event(#""event":"idle""#)
        try link()?.event(#""event":"turn_started","turn":1,"input":"bonjour""#)
        let c = try XCTUnwrap(chat.conversation)
        chat.seen(c)
        XCTAssertEqual(c.title, PetChat.title)

        // The model's rename tool (or the titler) names it: the name goes back, in the engine
        // too, so the log and the sidebar keep it.
        try link()?.event(#""event":"titled","title":"bonjour greeting""#)
        XCTAssertEqual(c.title, PetChat.title)
        XCTAssertEqual(link()?.sent.last?["op"] as? String, "set_title")
        XCTAssertEqual(link()?.sent.last?["title"] as? String, PetChat.title)

        // A rename from the sidebar or the phone is refused.
        let before = link()?.sent.count
        await Library.shared.rename("s", to: "something else")
        XCTAssertEqual(c.title, PetChat.title)
        XCTAssertEqual(link()?.sent.count, before)

        // Any other session's title is left alone.
        let other = Conversation(folder: URL(fileURLWithPath: "/tmp/pet"), link: QueueLink(), replay: false, session: "o")
        made.append(other)
        chat.keepTitle(other)
        XCTAssertNil(other.title)
    }

    func testItsOwnRepliesNeverBecomePads() {
        Library.shared.setPet("s")
        let pet = Pet()
        pet.turnEnded(title: "frog", session: "s", row: "s", end: .complete, frontmost: false)
        pet.noted(title: "frog", body: "hi", urgency: .done, session: "s", row: "s", frontmost: false)
        pet.asked(project: "chat", request: "Bash", id: "p", session: "s", row: "s", frontmost: false)
        XCTAssertTrue(pet.brain.pads.isEmpty, "they're in the chat beside it")
        pet.turnEnded(title: "other", session: "o", row: "o", end: .complete, frontmost: false)
        XCTAssertEqual(pet.brain.pads.count, 1)
    }

    func testItNeverStartsOnAppleIntelligenceByDefault() throws {
        let name = "pet-model-\(UUID().uuidString)"
        let d = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { d.removePersistentDomain(forName: name) }
        XCTAssertEqual(Workspace.startingModel(d, apple: true), AppleIntelligence.spec, "a new window would")
        XCTAssertNil(PetChat.startingModel(d), "the pet leaves it to frog's own default")
        d.set("ollama/qwen3:8b", forKey: "lastModel")
        XCTAssertEqual(PetChat.startingModel(d), "ollama/qwen3:8b", "what you picked last")
        d.set("anthropic/claude-sonnet-5", forKey: "defaultModel")
        XCTAssertEqual(PetChat.startingModel(d), "anthropic/claude-sonnet-5", "what Settings fixes wins")
    }

    func testAModelChosenForTheFrogWins() throws {
        let name = "pet-model-\(UUID().uuidString)"
        let d = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { d.removePersistentDomain(forName: name) }
        d.set("anthropic/claude-sonnet-5", forKey: "defaultModel")
        d.set("", forKey: PetChat.modelKey)
        XCTAssertEqual(PetChat.startingModel(d), "anthropic/claude-sonnet-5", "empty is the usual rule")
        d.set("ollama/qwen3:8b", forKey: PetChat.modelKey)
        XCTAssertEqual(PetChat.startingModel(d), "ollama/qwen3:8b", "the frog's own choice wins")
    }

    func testChangingTheFrogsModelMovesItsConversation() throws {
        let name = "pet-model-\(UUID().uuidString)"
        let d = try XCTUnwrap(UserDefaults(suiteName: name))
        defer {
            d.removePersistentDomain(forName: name)
            _ = Library.shared.takeStored("s")
        }
        var unused: [String?] = []
        let (chat, link) = chat(resumes: &unused)
        d.set("ollama/qwen3:8b", forKey: PetChat.modelKey)
        chat.modelChanged(d)
        XCTAssertNil(Library.shared.storedModel("s"), "no session yet: the first one starts on it")

        // Stopped: stored for its next start.
        Library.shared.setPet("s")
        chat.modelChanged(d)
        XCTAssertEqual(Library.shared.storedModel("s"), "ollama/qwen3:8b")
        _ = Library.shared.takeStored("s")

        // Live: moves now.
        chat.send("hi")
        try link()?.event(#""event":"idle""#)
        chat.modelChanged(d)
        XCTAssertEqual(link()?.sent.last?["op"] as? String, "set_model")
        XCTAssertNil(Library.shared.storedModel("s"))

        // Back to "same as new conversations": it keeps the model it has.
        d.set("", forKey: PetChat.modelKey)
        let before = link()?.sent.count
        chat.modelChanged(d)
        XCTAssertEqual(link()?.sent.count, before)
    }
}
