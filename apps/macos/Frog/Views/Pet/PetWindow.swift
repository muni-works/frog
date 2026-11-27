import AppKit
import SwiftUI

/// The pet's panel: borderless, clear, above other apps' windows and on every Space, never
/// main, and key only while its message box is open, so it can't take focus from whatever
/// you're typing in. It is only as big as
/// the frog and its pads (`PetLayout`), so nothing under the rest of the screen is covered.
@MainActor
final class PetWindow {
    private let pet: Pet
    private let panel: PetPanel
    private var timer: Timer?
    private var fast = false
    private var wasKeyed = false
    private var wasReplying = false

    init(pet: Pet) {
        self.pet = pet
        panel = PetPanel(contentRect: NSRect(origin: .zero, size: PetLayout.frog),
                         styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        // A panel hides when its app isn't frontmost; the pet's whole job is to be there then.
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        panel.isMovable = false
        panel.animationBehavior = .none
        panel.becomesKeyOnlyIfNeeded = true
        let host = PetHost(rootView: PetView(pet: pet))
        // The frame is ours to set (`refit`). A hosting view as the content view holds the
        // window to its content's minimum height, which keeps a sleeping frog from sinking;
        // inside a plain container it just fills whatever the panel is.
        host.sizingOptions = []
        let container = NSView(frame: NSRect(origin: .zero, size: PetLayout.frog))
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        panel.contentView = container
    }

    func show() {
        refit()
        panel.orderFrontRegardless()
    }

    func close() {
        timer?.invalidate()
        timer = nil
        panel.orderOut(nil)
    }

    /// Size and place the panel for what the pet shows now, and pace the pointer timer to
    /// match: slow while nobody is near (only watching for the pointer to come close, and for
    /// old news to fade), fast while its eyes are following.
    func refit() {
        guard let screen = NSScreen.screens.first else { return }
        let size = PetLayout.size(awake: pet.awake, pads: pet.rows, composing: pet.composing)
        let frame = NSRect(origin: PetLayout.origin(visible: screen.visibleFrame), size: size)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        // The chat and a pad's reply field are the only times the panel takes the keyboard.
        // It's a non-activating panel, so it becomes key without bringing frog forward over
        // the app you're in. It takes the keyboard once, as one opens: click back into your
        // app and the chat stays up (a reply takes a while) without holding your keys.
        if pet.wantsKeys {
            // A reply opened beside an open chat takes it again: its field needs the keys.
            if !wasKeyed || (pet.replying != nil && !wasReplying) { panel.makeKey() }
        } else if panel.isKeyWindow {
            // Hand the keyboard back to whatever had it.
            panel.orderOut(nil)
            panel.orderFrontRegardless()
        }
        wasKeyed = pet.wantsKeys
        wasReplying = pet.replying != nil
        pace(fast: pet.brain.near)
    }

    private func pace(fast: Bool) {
        guard timer == nil || fast != self.fast else { return }
        self.fast = fast
        timer?.invalidate()
        let t = Timer(timeInterval: fast ? 1.0 / 30 : 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        t.tolerance = fast ? 0.005 : 0.05
        // Common modes: the pet keeps watching while a menu or a drag runs the loop.
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        // The Dock showing or hiding moves the usable screen's bottom edge; follow it.
        if let screen = NSScreen.screens.first {
            let origin = PetLayout.origin(visible: screen.visibleFrame)
            if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
        }
        pet.pointer(at: NSEvent.mouseLocation, frame: panel.frame)
    }
}

private final class PetPanel: NSPanel {
    var onResignKey: (() -> Void)?
    /// Key only for the message box's text field (`becomesKeyOnlyIfNeeded`): a click on the
    /// frog or a pad never takes the keyboard from the app you're in.
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func resignKey() {
        super.resignKey()
        onResignKey?()
    }
}

/// Takes the first click: the panel is never key, so without this the click that should land
/// on a pad would be spent on nothing.
private final class PetHost: NSHostingView<PetView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - The view

struct PetView: View {
    let pet: Pet

    var body: some View {
        let awake = pet.awake
        VStack(alignment: .leading, spacing: 0) {
            if awake {
                if pet.composing {
                    PetChatPanel(pet: pet)
                        .frame(height: PetLayout.composerHeight)
                        .padding(.bottom, PetLayout.padSpacing)
                }
                if let quip = pet.quip {
                    PetBubble(text: quip)
                        .frame(height: PetLayout.padHeight)
                        .padding(.bottom, PetLayout.padSpacing)
                }
                ForEach(pet.brain.pads) { pad in
                    Group {
                        if pet.replying == pad.id {
                            PetReplyField(pad: pad, pet: pet)
                        } else {
                            PetPadRow(pad: pad, pet: pet)
                        }
                    }
                        .frame(height: PetLayout.padHeight)
                        .padding(.bottom, PetLayout.padSpacing)
                }
            }
            // A real button, so VoiceOver's press pokes it the way a click does. The frog is the
            // app mark, live (`FrogFace`): its moods are the ones the activity pill wears.
            Button { pet.poke() } label: {
                FrogFace(mood: pet.mood, size: PetLayout.face, hop: pet.hops,
                         animating: awake || pet.mood != .idle, look: pet.gaze)
                    // The mark's square has empty grid under the feet; awake, drop that below
                    // the screen edge so the frog sits on it. Asleep, the top of the square is
                    // what shows: its eyes, over the edge.
                    .offset(y: awake ? PetLayout.feetGap : 0)
                    .frame(width: PetLayout.frog.width,
                           height: awake ? PetLayout.frog.height : PetLayout.asleepHeight,
                           alignment: awake ? .bottom : .top)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button("Hide Frog Pet") { pet.hide() }
            }
            .help("Message frog")
            .accessibilityLabel("Frog pet")
        }
        // Asleep, the panel is shorter than the frog: pin the frog's top so its eyes are the
        // part that shows. Awake, it sits on the bottom edge with its pads above it.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: awake ? .bottomLeading : .topLeading)
    }
}

/// One pad: what it is, whose it is, and one click to go there. A permission request that
/// a plain Allow can answer has Deny and Allow on it; a finished turn, a way to reply.
private struct PetPadRow: View {
    let pad: PetPad
    let pet: Pet

    private var symbol: String {
        switch pad.kind {
        case .finished: "checkmark.circle"
        case .note: "bell"
        case .permission: "hand.raised"
        }
    }

    /// A lily pad for news, amber for a session that's stopped until you answer.
    private var fill: Color {
        pad.kind == .permission
            ? Color(red: 0.98, green: 0.78, blue: 0.46)
            : FrogMark.skin
    }

    private var ink: Color {
        pad.kind == .permission
            ? Color(red: 0.25, green: 0.14, blue: 0.01)
            : FrogMark.ink
    }

    var body: some View {
        HStack(spacing: 6) {
            Button { pet.take(pad) } label: {
                HStack(spacing: 5) {
                    Image(systemName: symbol).font(.system(size: 11, weight: .medium))
                    Text(pad.title).font(.frog(size: 12, weight: .medium)).layoutPriority(1)
                    if let detail = pad.detail {
                        Text(detail).font(.frog(size: 12)).opacity(0.75).truncationMode(.tail)
                    }
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .help(pad.detail.map { "\(pad.title): \($0)" } ?? pad.title)
            if pad.kind == .permission, pad.decides {
                action("xmark", "Deny") { pet.decide(pad, .deny) }
                action("checkmark", "Allow") { pet.decide(pad, .allow) }
            } else if pad.kind == .finished, pad.row ?? pad.session != nil {
                action("arrowshape.turn.up.left", "Reply") { pet.startReply(pad) }
            }
        }
        .buttonStyle(.plain)
        .lineLimit(1)
        .foregroundStyle(ink)
        .padding(.horizontal, 10)
        .frame(maxHeight: .infinity)
        .background(fill, in: Capsule())
        .frame(maxWidth: PetLayout.padWidth, alignment: .leading)
    }

    private func action(_ symbol: String, _ label: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .help(label)
        .accessibilityLabel(label)
    }
}

/// A finished pad turned into a one-line reply to its session. Return sends it, Escape or the
/// close button puts the pad back.
private struct PetReplyField: View {
    let pad: PetPad
    let pet: Pet
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            TextField("Reply to \(pad.title)", text: $text)
                .textFieldStyle(.plain)
                .font(.frog(size: 12))
                .focused($focused)
                .onSubmit { pet.reply(pad, text) }
                .onExitCommand { pet.stopReply() }
                .help("Reply to \(pad.title): Return sends, Escape cancels")
                .accessibilityLabel("Reply to \(pad.title)")
            Button { pet.stopReply() } label: {
                Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.plain)
            .help("Cancel reply")
            .accessibilityLabel("Cancel reply")
        }
        .foregroundStyle(FrogMark.ink)
        .padding(.horizontal, 10)
        .frame(maxHeight: .infinity)
        .background(FrogMark.skin, in: Capsule())
        .frame(maxWidth: PetLayout.padWidth, alignment: .leading)
        .onAppear { focused = true }
    }
}

/// What the frog says when poked with nothing to hand over.
private struct PetBubble: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.frog(size: 12, weight: .medium))
            .foregroundStyle(FrogMark.ink)
            .padding(.horizontal, 10)
            .frame(maxHeight: .infinity)
            .background(FrogMark.skin, in: Capsule())
            .frame(maxWidth: PetLayout.padWidth, alignment: .leading)
    }
}

/// The chat beside the frog: its one conversation, newest at the bottom, and a field. Return
/// sends; Escape or a click on the frog closes it. Clicking back into another app leaves it up.
private struct PetChatPanel: View {
    let pet: Pet
    @State private var text = ""
    @FocusState private var focused: Bool

    private static let shape = RoundedRectangle(cornerRadius: 14)

    var body: some View {
        let conversation = pet.chat.conversation
        VStack(spacing: 0) {
            header
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if let conversation, !conversation.turns.isEmpty {
                            let last = conversation.turns.last?.id
                            ForEach(conversation.turns.suffix(12)) { turn in
                                PetTurn(turn: turn, writing: turn.id == last && conversation.busy && !turn.finished)
                            }
                            PetStatus(conversation: conversation)
                        } else {
                            Text(pet.chat.session == nil
                                 ? "This is frog's one conversation. It stays, and it's in the sidebar too."
                                 : "Say something to pick up where you left off.")
                                .font(.frog(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                }
                .onChange(of: tail(conversation)) { proxy.scrollTo("end", anchor: .bottom) }
                .onAppear { proxy.scrollTo("end", anchor: .bottom) }
            }
            Divider()
            TextField("Message frog", text: $text)
                .textFieldStyle(.plain)
                .font(.frog(size: 13))
                .focused($focused)
                .onSubmit {
                    pet.send(text)
                    text = ""
                    focused = true
                }
                .onExitCommand { pet.stopComposing() }
                .padding(.horizontal, 12)
                .frame(height: 36)
        }
        .background(Color(nsColor: .windowBackgroundColor), in: Self.shape)
        .clipShape(Self.shape)
        .overlay(Self.shape.strokeBorder(Color(nsColor: .separatorColor)))
        .onAppear { focused = true }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text(PetChat.title).font(.frog(size: 12, weight: .medium))
            // Which model is answering: the chat is long-lived, so it should never be a
            // surprise (change it from the conversation in Frog).
            if let model = pet.chat.conversation?.status?.model {
                Text(model).font(.frog(size: 11)).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button { pet.openInWindow() } label: { Image(systemName: "arrow.up.forward.app") }
                .help("Open in Frog")
                .accessibilityLabel("Open in Frog")
                .disabled(pet.chat.session == nil)
            Button { pet.stopComposing() } label: { Image(systemName: "xmark") }
                .help("Close")
                .accessibilityLabel("Close")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .frame(height: 30)
    }

    /// Changes whenever there is more to scroll to: a new turn, or more of the reply.
    private func tail(_ c: Conversation?) -> Int {
        guard let c, let turn = c.turns.last else { return 0 }
        return c.turns.count * 100_000 + turn.items.reduce(0) { $0 + $1.streamedText.count }
    }
}

/// One exchange: what you said, then frog's answer (the messages after its last tool call,
/// the same split the transcript makes).
private struct PetTurn: View {
    let turn: TurnState
    let writing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !turn.input.isEmpty {
                Text(turn.input)
                    .font(.frog(size: 12.5))
                    .foregroundStyle(FrogMark.ink)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(FrogMark.skin, in: RoundedRectangle(cornerRadius: 10))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .textSelection(.enabled)
            }
            ForEach(TurnParts(turn).answer.filter { $0.kind == .message }) { item in
                ReplyText(text: item.streamedText, writing: writing)
                    .font(.frog(size: 12.5))
            }
        }
    }
}

/// Under the last turn: what frog is doing, what it's stopped on, or why it can't go on.
private struct PetStatus: View {
    let conversation: Conversation

    var body: some View {
        if let failure = conversation.failure {
            Text(failure).font(.frog(size: 12)).foregroundStyle(.red)
        } else if let ask = conversation.permission {
            VStack(alignment: .leading, spacing: 6) {
                Text("Needs you: \(ask.name) \(ask.arg)")
                    .font(.frog(size: 12))
                    .lineLimit(3)
                HStack(spacing: 8) {
                    Button("Deny") { conversation.answer(.deny) }
                    Button("Allow") { conversation.answer(.allow) }
                        .keyboardShortcut(.defaultAction)
                }
                .controlSize(.small)
            }
        } else if conversation.busy, conversation.turns.last?.finished == false {
            Text(conversation.liveActivity ?? "thinking…")
                .font(.frog(size: 12))
                .foregroundStyle(.secondary)
        }
    }
}
