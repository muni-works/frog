import XCTest
@testable import Frog

/// The frog pet's rules: what earns a pad, which pad goes when it holds too many, when it
/// wakes, and that its panel is never bigger than what it shows.
@MainActor
final class PetTests: XCTestCase {
    private func pad(_ id: String, _ kind: PetPad.Kind = .finished) -> PetPad {
        PetPad(id: id, kind: kind, title: id, detail: nil, session: id, row: id)
    }

    func testAsleepUntilSomethingToShowOrSomeoneNear() {
        var brain = PetBrain()
        XCTAssertFalse(brain.awake)
        brain.near = true
        XCTAssertTrue(brain.awake)
        brain.near = false
        brain.add(pad("a"))
        XCTAssertTrue(brain.awake, "a pad keeps it up with nobody near")
        brain.remove("a")
        XCTAssertFalse(brain.awake)
    }

    func testNewestFirstAndTheSameIdIsOnePad() {
        var brain = PetBrain()
        brain.add(pad("a"))
        brain.add(pad("b"))
        var again = pad("a")
        again.title = "a, twice"
        brain.add(again)
        XCTAssertEqual(brain.pads.map(\.id), ["b", "a"])
        XCTAssertEqual(brain.pads.last?.title, "a, twice")
    }

    func testOverCapacityDropsOldNewsBeforeBlockedWork() {
        var brain = PetBrain()
        brain.add(pad("ask", .permission))
        brain.add(pad("note", .note))
        brain.add(pad("f1"))
        brain.add(pad("f2"))
        brain.add(pad("f3"))
        XCTAssertEqual(brain.pads.count, PetBrain.capacity)
        XCTAssertEqual(brain.pads.map(\.id), ["f3", "f2", "note", "ask"], "the oldest finished pad went")

        // With no finished pads left to drop, a note goes before a permission request.
        var blocked = PetBrain()
        for id in ["p1", "p2", "p3"] { blocked.add(pad(id, .permission)) }
        blocked.add(pad("note", .note))
        blocked.add(pad("p4", .permission))
        XCTAssertEqual(blocked.pads.map(\.id), ["p4", "p3", "p2", "p1"])
    }

    func testComingForwardClearsOnlyWhatFinished() {
        var brain = PetBrain()
        brain.add(pad("ask", .permission))
        brain.add(pad("note", .note))
        brain.add(pad("done"))
        brain.cameForward()
        XCTAssertEqual(brain.pads.map(\.id), ["note", "ask"])
    }

    func testWakesWithinTheRadiusOfItsFrame() {
        let frame = CGRect(x: 18, y: 0, width: 56, height: 20)
        XCTAssertTrue(PetBrain.isNear(CGPoint(x: 40, y: 10), frame: frame))
        XCTAssertTrue(PetBrain.isNear(CGPoint(x: 74 + PetBrain.wakeRadius - 1, y: 10), frame: frame))
        XCTAssertFalse(PetBrain.isNear(CGPoint(x: 74 + PetBrain.wakeRadius + 1, y: 10), frame: frame))
    }

    func testGazeIsAShortStepTowardThePointer() {
        let right = PetBrain.gaze(from: .zero, to: CGPoint(x: 500, y: 0))
        XCTAssertEqual(right.width, 2.5, accuracy: 0.001)
        XCTAssertEqual(right.height, 0, accuracy: 0.001)
        XCTAssertEqual(PetBrain.gaze(from: .zero, to: CGPoint(x: 0.5, y: 0)), .zero, "on the eye: no jitter")
    }

    func testPanelIsOnlyAsBigAsWhatItShows() {
        XCTAssertEqual(PetLayout.size(awake: false, pads: 3), CGSize(width: PetLayout.face, height: PetLayout.asleepHeight), "asleep: just its eyes")
        let writing = PetLayout.size(awake: true, pads: 1, composing: true)
        XCTAssertEqual(writing.width, PetLayout.composerWidth)
        XCTAssertEqual(writing.height, PetLayout.frog.height + PetLayout.padHeight + PetLayout.composerHeight + 2 * PetLayout.padSpacing)
        XCTAssertEqual(PetLayout.size(awake: true, pads: 0), PetLayout.frog)
        let two = PetLayout.size(awake: true, pads: 2)
        XCTAssertEqual(two.width, PetLayout.padWidth)
        XCTAssertEqual(two.height, PetLayout.frog.height + 2 * (PetLayout.padHeight + PetLayout.padSpacing))
        // It sits on the usable screen's bottom edge, so it rides up when the Dock shows.
        let visible = CGRect(x: 0, y: 70, width: 1440, height: 800)
        XCTAssertEqual(PetLayout.origin(visible: visible), CGPoint(x: PetLayout.inset, y: 70))
    }

    func testAFinishedTurnIsAPadOnlyWhenYouAreElsewhereAndItCompleted() {
        let pet = Pet()
        pet.turnEnded(title: "fix auth", session: "s", row: "s", end: .complete, frontmost: true)
        XCTAssertTrue(pet.brain.pads.isEmpty, "you're looking at frog: nothing to hand over")
        pet.turnEnded(title: "fix auth", session: "s", row: "s", end: .cancelled, frontmost: false)
        XCTAssertTrue(pet.brain.pads.isEmpty, "you cancelled it: not news")
        pet.turnEnded(title: "fix auth", session: "s", row: "s", end: .complete, frontmost: false)
        pet.turnEnded(title: "fix auth", session: "s", row: "s", end: .complete, frontmost: false)
        XCTAssertEqual(pet.brain.pads.map(\.title), ["fix auth"], "one session, one pad")
        XCTAssertEqual(pet.hops, 1, "it hops for a new pad, not for the same one again")
    }

    func testNotesAndPermissionRequests() {
        let pet = Pet()
        pet.noted(title: "build", body: "quiet", urgency: .silent, session: "s", row: "s", frontmost: false)
        XCTAssertTrue(pet.brain.pads.isEmpty, "a silent note stays in the transcript")
        pet.noted(title: "build", body: "tests pass", urgency: .done, session: "s", row: "s", frontmost: true)
        pet.asked(project: "frog", request: "Bash", id: "perm-0", session: "s", row: "s", frontmost: true)
        XCTAssertTrue(pet.brain.pads.isEmpty, "frog is in front: the note and the card are on screen")
        pet.noted(title: "build", body: "tests pass", urgency: .done, session: "s", row: "s", frontmost: false)
        pet.asked(project: "frog", request: "Bash", id: "perm-1", session: "s", row: "s", frontmost: false)
        XCTAssertEqual(pet.brain.pads.map(\.kind), [.permission, .note])
        pet.answered("perm-1")
        XCTAssertEqual(pet.brain.pads.map(\.kind), [.note], "answered anywhere, the pad goes")
        XCTAssertEqual(pet.rows, 1)
    }

    func testIgnoredNewsFadesButBlockedWorkStays() {
        var brain = PetBrain()
        let start = Date.now
        var note = pad("note", .note); note.at = start
        var done = pad("done"); done.at = start
        var ask = pad("ask", .permission); ask.at = start
        for p in [note, done, ask] { brain.add(p) }
        XCTAssertFalse(brain.expire(now: start.addingTimeInterval(PetBrain.noteLife - 1)))
        XCTAssertTrue(brain.expire(now: start.addingTimeInterval(PetBrain.noteLife + 1)))
        XCTAssertEqual(brain.pads.map(\.id), ["ask", "done"], "the note went first")
        XCTAssertTrue(brain.expire(now: start.addingTimeInterval(PetBrain.finishedLife + 1)))
        XCTAssertEqual(brain.pads.map(\.id), ["ask"], "a permission request never fades")
    }

    func testHiddenItTakesNothingAndKeepsNothing() {
        let pet = Pet()
        pet.turnEnded(title: "a", session: "a", row: "a", end: .complete, frontmost: false)
        pet.setEnabled(false)
        XCTAssertTrue(pet.brain.pads.isEmpty, "hiding it drops what it held")
        pet.turnEnded(title: "b", session: "b", row: "b", end: .complete, frontmost: false)
        pet.asked(project: "frog", request: "Bash", id: "p", session: "b", row: "b", frontmost: false)
        XCTAssertTrue(pet.brain.pads.isEmpty, "hidden, it collects nothing to show later")
        XCTAssertEqual(pet.hops, 1, "and makes no fuss about it")
        pet.setEnabled(true)
        pet.turnEnded(title: "c", session: "c", row: "c", end: .complete, frontmost: false)
        XCTAssertEqual(pet.brain.pads.map(\.title), ["c"])
    }

    func testItWearsTheMoodOfWhatIsHappening() {
        let pet = Pet()
        XCTAssertEqual(pet.mood, .idle)
        pet.live("s", running: true)
        XCTAssertEqual(pet.mood, .working, "a turn is running: it pumps its throat")
        pet.asked(project: "frog", request: "Bash", id: "p", session: "s", row: "s", frontmost: false)
        XCTAssertEqual(pet.mood, .waiting, "stopped on a question beats working")
        pet.answered("p")
        pet.live("s", running: false)
        XCTAssertEqual(pet.mood, .idle)
    }

    func testClickingOpensTheMessageBoxAndKeepsItAwake() {
        let pet = Pet()
        XCTAssertFalse(pet.awake)
        pet.poke()
        XCTAssertTrue(pet.composing)
        XCTAssertTrue(pet.awake, "the box holds it up with nobody near")
        pet.send("   ")
        XCTAssertTrue(pet.composing, "nothing typed: nothing sent, the box stays")
        pet.poke()
        XCTAssertFalse(pet.composing, "a second click closes it")
        pet.stopComposing()
        XCTAssertFalse(pet.awake)
    }

    func testTheFaceFollowsWhatIsHappening() {
        XCTAssertEqual(PetBrain.mood(asking: false, flash: nil, live: []), .idle)
        XCTAssertEqual(PetBrain.mood(asking: false, flash: nil, live: [.thinking]), .thinking)
        XCTAssertEqual(PetBrain.mood(asking: false, flash: nil, live: [.thinking, .reading]), .reading)
        XCTAssertEqual(PetBrain.mood(asking: false, flash: nil, live: [.reading, .working]), .working, "the busiest session wins")
        XCTAssertEqual(PetBrain.mood(asking: false, flash: .done, live: [.thinking]), .done, "a turn that just ended shows")
        XCTAssertEqual(PetBrain.mood(asking: true, flash: .sad, live: [.working]), .waiting, "a question beats everything")
    }

    func testATurnEndingFlashesDoneOrSad() {
        let pet = Pet()
        pet.turnEnded(title: "a", session: "a", row: "a", end: .cancelled, frontmost: true)
        XCTAssertNil(pet.flash, "you cancelled it: no reaction")
        pet.turnEnded(title: "a", session: "a", row: "a", end: .complete, frontmost: true)
        XCTAssertEqual(pet.flash, .done)
        XCTAssertTrue(pet.brain.pads.isEmpty)
        XCTAssertEqual(pet.mood, .idle, "asleep with nothing running: it doesn't open its eyes for it")
        pet.poke()
        XCTAssertEqual(pet.mood, .done, "awake, it shows")
        pet.turnEnded(title: "a", session: "a", row: "a", end: .error(EngineError(type: "api_error", status: nil, message: "boom")), frontmost: true)
        XCTAssertEqual(pet.mood, .sad)
        pet.setEnabled(false)
        XCTAssertNil(pet.flash)
        XCTAssertEqual(pet.mood, .idle)
    }

    func testAPermissionPadSaysWhatItWantsAndWhetherItCanBeAllowedHere() {
        let pet = Pet()
        pet.asked(project: "frog", request: "Bash", arg: "git push", decides: true, id: "p1", session: "s", row: "s", frontmost: false)
        pet.asked(project: "frog", request: "Customize", id: "p2", session: "t", row: "t", frontmost: false)
        XCTAssertEqual(pet.brain.pads.map(\.detail), ["needs you: Customize", "Bash git push"])
        XCTAssertEqual(pet.brain.pads.map(\.decides), [false, true], "a proposal only opens its card")
        pet.asked(project: "frog", request: "Bash", arg: String(repeating: "x", count: 80) + "\nsecond line", id: "p3", session: "u", row: "u", frontmost: false)
        XCTAssertEqual(pet.brain.pads.first?.detail, "needs you: Bash " + String(repeating: "x", count: 60) + "…", "first line, cut short")
    }

    func testReplyingTakesTheKeyboardOnlyWhileTheFieldIsOpen() {
        let pet = Pet()
        var reached: [String] = []
        pet.reach = { id in reached.append(id); return nil }
        pet.asked(project: "frog", request: "Bash", id: "ask", session: "s", row: "s", frontmost: false)
        pet.turnEnded(title: "fix auth", session: "s", row: "r", end: .complete, frontmost: false)
        let ask = pet.brain.pads[1], done = pet.brain.pads[0]
        pet.startReply(ask)
        XCTAssertNil(pet.replying, "only a finished turn takes a reply")
        XCTAssertFalse(pet.wantsKeys)
        pet.startReply(done)
        XCTAssertEqual(pet.replying, done.id)
        XCTAssertTrue(pet.wantsKeys)
        pet.reply(done, "  ")
        XCTAssertEqual(pet.replying, done.id, "nothing typed: nothing sent, the field stays")
        XCTAssertTrue(reached.isEmpty)
        pet.reply(done, "and the docs")
        XCTAssertEqual(reached, ["r"], "it goes to the session's row")
        XCTAssertNil(pet.replying)
        XCTAssertFalse(pet.wantsKeys)
        XCTAssertEqual(pet.quip, "couldn't reach it")
        XCTAssertEqual(pet.brain.pads.count, 2, "unreachable: the pad stays, to open it in frog")
        pet.startReply(done)
        pet.setEnabled(false)
        XCTAssertNil(pet.replying, "hiding it closes the field")
    }

    func testAReplyFieldGoesWithItsPad() {
        let pet = Pet()
        pet.turnEnded(title: "a", session: "a", row: "a", end: .complete, frontmost: false)
        pet.startReply(pet.brain.pads[0])
        XCTAssertTrue(pet.wantsKeys)
        for id in ["b", "c", "d", "e"] {
            pet.asked(project: "frog", request: "Bash", id: id, session: id, row: id, frontmost: false)
        }
        XCTAssertNil(pet.replying, "pushed out by blocked work: the field went with it")
        XCTAssertFalse(pet.wantsKeys)
        XCTAssertFalse(pet.awake && pet.brain.pads.isEmpty)
    }

    func testRunningSessionsLendTheirFaces() {
        let pet = Pet()
        var faces: [String: FrogMood] = ["a": .thinking]
        pet.face = { faces[$0] }
        pet.live("a", running: true)
        XCTAssertEqual(pet.mood, .thinking)
        faces["a"] = .reading
        XCTAssertEqual(pet.mood, .reading)
        pet.live("b", running: true)
        XCTAssertEqual(pet.mood, .working, "one not open here reads as working, and wins")
    }
}
