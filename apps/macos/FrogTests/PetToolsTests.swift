import Foundation
import Network
import XCTest
@testable import Frog

/// The frog's conversation does its work through other sessions: it launches as a
/// `--companion` chat on every path (no folder of its own, the engine's frog prompt), its
/// own session can't be archived by a session tool, and a session it starts is filed under it.
@MainActor
final class PetToolsTests: XCTestCase {
    /// `Library.shared` persists to the host app's defaults (shared with every dev build).
    private static let keys = ["petSession", "pinnedSessions", "archivedSessions", "sessionParents",
                               "defaultModel", "newMessageModelPolicy"]
    private var saved: [String: Any] = [:]

    override func setUpWithError() throws {
        try XCTSkipUnless(FeatureFlags.pet, "the pet is behind FeatureFlags.pet")
        saved = Self.keys.reduce(into: [:]) { d, k in d[k] = UserDefaults.standard.object(forKey: k) }
        Library.shared.clearPetForTesting()
    }

    override func tearDown() {
        Library.shared.clearPetForTesting()
        for k in Self.keys {
            if let v = saved[k] { UserDefaults.standard.set(v, forKey: k) } else { UserDefaults.standard.removeObject(forKey: k) }
        }
        if let real = saved["petSession"] as? String { Library.shared.setPet(real) }
    }

    func testThePetIsACompanionChatOnEveryLaunchPath() {
        Library.shared.setPet("pet-tools-s")
        // Fresh: the pet's own launch.
        let fresh = Workspace.launch(PetChat.companion, chat: true, model: nil).arguments
        XCTAssertTrue(fresh.contains("--chat") && fresh.contains("--companion"), "\(fresh)")
        // Resumed by the pet or the broker, or reopened in a window: still a companion.
        let resumed = SessionBroker.resumeArguments("pet-tools-s", chat: true)
        XCTAssertTrue(resumed.contains("--companion"), "\(resumed)")
        let window = Workspace.launch(["-r", "pet-tools-s"], chat: true, model: nil).arguments
        XCTAssertTrue(window.contains("--companion"), "\(window)")
        // Any other chat is unchanged.
        XCTAssertFalse(SessionBroker.resumeArguments("other-chat", chat: true).contains("--companion"))
        XCTAssertFalse(Workspace.launch(["-r", "other-chat"], chat: true, model: nil).arguments.contains("--companion"))
        XCTAssertFalse(Workspace.launch([], chat: true, model: nil).arguments.contains("--companion"))
        // What the frog starts is an ordinary worker, not a companion.
        let req = SessionBroker.StartRequest(title: "t", prompt: "p", cwd: nil, model: nil, mode: nil,
                                             worktree: false, allowMainCheckout: false)
        XCTAssertFalse(SessionBroker.engineFlags(req: req, parent: nil).contains("--companion"))
    }

    /// Another session's ArchiveSession on the frog's conversation is an error, not a reported
    /// archive that `Library` then silently ignores.
    func testArchiveSessionRefusesTheFrogsOwnConversation() {
        Library.shared.setPet("pet-tools-s")
        let b = SessionBroker()
        let frog = SessionBroker.Entry(id: "pet-tools-s", name: "frog", state: "idle")
        let other = SessionBroker.Entry(id: "pet-tools-o", name: "Other", state: "idle")
        b.directory = { [frog, other] }
        var archived: [String: Bool] = [:]
        b.archiver = { archived[$0] = $1 }
        let link = QueueLink()
        let caller = Conversation(folder: URL(fileURLWithPath: "/tmp/pet-tools"), link: link, replay: false, session: "pet-tools-c")
        b.handle(SessionRequest(id: "r1", item: "t1", tool: "ArchiveSession",
                                input: .object(["id": .string("frog")])), from: caller)
        XCTAssertNil(archived["pet-tools-s"])
        let reply = link.sent.last { $0["op"] as? String == "session_reply" }
        XCTAssertNotNil(reply?["error"], "\(String(describing: reply))")
        // Any other session still archives.
        b.handle(SessionRequest(id: "r2", item: "t2", tool: "ArchiveSession",
                                input: .object(["id": .string("Other")])), from: caller)
        XCTAssertEqual(archived["pet-tools-o"], true)
    }

    /// End to end with the real engine and a stand-in model: the frog is asked to do something
    /// in a folder, calls StartSession, and the broker starts that session there, filed under
    /// the frog, and the session runs its turn.
    func testTheFrogStartsASessionForWorkInAFolder() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "frog-pet-tools-\(UUID().uuidString)")
        let repo = home.appending(path: "repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let model = try await StartingModel.start(cwd: repo.path)
        defer { model.stop() }
        Frog.overrides = [
            "HOME": home.path,
            "FROG_BASE_URL": "http://127.0.0.1:\(model.port)/v1",
            "FROG_API_KEY": "test",
            "FROG_KEYCHAIN": "off",
        ]
        defer { Frog.overrides = [:] }
        UserDefaults.standard.set("cloud/qwen3-coder-next", forKey: "defaultModel")

        let chat = PetChat()
        // The frog's session exists (and the sidebar lists it) before it starts anything, as
        // it does in use: a parent the sidebar has no row for isn't recorded (`liveParent`).
        chat.send("hello")
        let pet = try XCTUnwrap(chat.conversation)
        var made: [Conversation] = [pet]
        defer { for c in made { c.stop(reason: "test over"); if let id = c.sessionID { _ = SessionBroker.shared.adopt(id) } } }
        let deadline = ContinuousClock.now + .seconds(40)
        while ContinuousClock.now < deadline {
            if let id = pet.sessionID, !pet.busy, Library.shared.sessions.contains(where: { $0.id == id }) { break }
            Library.shared.refresh()
            try await Task.sleep(for: .milliseconds(200))
        }
        chat.send("fix the typo in the readme of my repo")
        while model.started == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let result = try XCTUnwrap(model.started, "no StartSession result; model saw \(model.requests) requests, pet tools: \(model.petTools)")
        let reply = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any], result)
        let id = try XCTUnwrap(reply["id"] as? String, result)
        XCTAssertEqual(URL(fileURLWithPath: reply["cwd"] as? String ?? "").resolvingSymlinksInPath().path,
                       repo.resolvingSymlinksInPath().path)
        // The broker holds it in the background (no window): take it, to check and stop it.
        let started = try XCTUnwrap(SessionBroker.shared.adopt(id))
        made.append(started)
        XCTAssertTrue(model.petTools.contains("StartSession"), "\(model.petTools)")
        XCTAssertFalse(model.petTools.contains("UseFolder") || model.petTools.contains("Bash"), "\(model.petTools)")
        XCTAssertTrue(model.sawFrogPrompt)
        XCTAssertTrue(Library.shared.isChild(id), "filed under the frog")
        while !model.childAnswered, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(model.childAnswered, "the started session ran its brief")
    }
}

/// A chat-completions endpoint standing in for the model: the frog's first request (the one
/// whose prompt carries "# You are the frog") gets a StartSession call for `cwd`, the frog's
/// next one a short reply, and any other session's request a one-word answer.
final class StartingModel: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "starting-model")
    private let cwd: String
    private(set) var port: UInt16 = 0
    private(set) var requests = 0
    private(set) var petTools: [String] = []
    private(set) var sawFrogPrompt = false
    private(set) var childAnswered = false
    /// The frog's StartSession tool result, as the engine handed it back.
    private(set) var started: String?

    private init(cwd: String) throws {
        self.cwd = cwd
        listener = try NWListener(using: .tcp, on: .any)
    }

    static func start(cwd: String) async throws -> StartingModel {
        let m = try StartingModel(cwd: cwd)
        m.listener.newConnectionHandler = { [weak m] c in m?.accept(c) }
        m.listener.start(queue: m.queue)
        for _ in 0..<250 {
            if let p = m.listener.port?.rawValue, p != 0 { m.port = p; return m }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw NSError(domain: "StartingModel", code: 1)
    }

    func stop() { listener.cancel() }

    private func accept(_ c: NWConnection) {
        c.start(queue: queue)
        read(c, Data())
    }

    private func read(_ c: NWConnection, _ buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if done || error != nil { c.cancel() } else { self.read(c, buffer) }
                return
            }
            let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
            let length = head.split(separator: "\r\n")
                .first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
            let body = buffer[end.upperBound...]
            if body.count < length, !done, error == nil { return self.read(c, buffer) }
            self.route(c, head: head, body: Data(body))
        }
    }

    private func route(_ c: NWConnection, head: String, body: Data) {
        guard head.contains("chat/completions") else {
            return send(c, "HTTP/1.1 404 Not Found\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}")
        }
        requests += 1
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        let messages = json["messages"] as? [[String: Any]] ?? []
        let system = messages.first { $0["role"] as? String == "system" }?["content"] as? String ?? ""
        guard system.contains("# You are the frog") else {
            childAnswered = true
            return stream(c, [["role": "assistant", "content": "done"]], finish: "stop")
        }
        sawFrogPrompt = true
        petTools = (json["tools"] as? [[String: Any]] ?? []).compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
        let lastUser = messages.last { $0["role"] as? String == "user" }?["content"] as? String ?? ""
        if !lastUser.contains("readme") {
            return stream(c, [["role": "assistant", "content": "Hi."]], finish: "stop")
        }
        if let tool = messages.last(where: { $0["role"] as? String == "tool" }) {
            started = tool["content"] as? String
            return stream(c, [["role": "assistant", "content": "Started it."]], finish: "stop")
        }
        let args: [String: Any] = [
            "title": "Fix readme typo",
            "cwd": cwd,
            "worktree": false,
            "prompt": "The user asked the frog to fix the typo in the readme of this repo. Find the readme, "
                + "correct the misspelled word without changing anything else, and reply with the line you "
                + "changed. Done looks like a readme with no typos and nothing else touched.",
        ]
        let argText = String(decoding: try! JSONSerialization.data(withJSONObject: args), as: UTF8.self)
        let call: [String: Any] = ["index": 0, "id": "call_1", "type": "function",
                                   "function": ["name": "StartSession", "arguments": argText]]
        stream(c, [["role": "assistant", "tool_calls": [call]]], finish: "tool_calls")
    }

    private func stream(_ c: NWConnection, _ deltas: [[String: Any]], finish: String) {
        func chunk(_ choice: [String: Any]?) -> String {
            var o: [String: Any] = ["id": "x", "object": "chat.completion.chunk", "choices": choice.map { [$0] } ?? []]
            if choice == nil { o["usage"] = ["prompt_tokens": 10, "completion_tokens": 1, "total_tokens": 11] }
            return String(decoding: try! JSONSerialization.data(withJSONObject: o), as: UTF8.self)
        }
        var chunks = deltas.map { chunk(["index": 0, "delta": $0, "finish_reason": NSNull()]) }
        chunks.append(chunk(["index": 0, "delta": [String: Any](), "finish_reason": finish]))
        chunks.append(chunk(nil))
        chunks.append("[DONE]")
        send(c, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
             + chunks.map { "data: \($0)\n\n" }.joined())
    }

    private func send(_ c: NWConnection, _ text: String) {
        c.send(content: Data(text.utf8), completion: .contentProcessed { _ in c.cancel() })
    }
}
