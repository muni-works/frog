import AppKit
import SwiftUI

/// The pet's panel: borderless, clear, above other apps' windows (and the menu bar, where the
/// frog hangs) and on every Space, never main, and key only while its message box is open, so
/// it can't take focus from whatever you're typing in. It is only as big as the frog and what
/// it holds out (`PetLayout`), so nothing under the rest of the screen is covered.
@MainActor
final class PetWindow {
    private let pet: Pet
    private let panel: PetPanel
    private var timer: Timer?
    private var fast = false
    private var wasKeyed = false
    private var wasReplying = false
    private var perch = PetPerch(x: 0, top: 0, bar: PetLayout.fallbackBar, notch: nil)
    #if DEBUG
    private var fakeNotch: NSPanel?
    #endif

    init(pet: Pet) {
        self.pet = pet
        let start = PetLayout.size(bar: PetLayout.fallbackBar)
        panel = PetPanel(contentRect: NSRect(origin: .zero, size: start),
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
        let container = NSView(frame: NSRect(origin: .zero, size: start))
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        panel.contentView = container
        panel.onBecomeKey = { [weak pet] in pet?.claimed() }
    }

    /// Where the frog hangs on the main screen (the one with the menu bar).
    private func find() -> PetPerch? {
        guard let screen = NSScreen.screens.first else { return nil }
        var (left, right, safeTop) = (screen.auxiliaryTopLeftArea, screen.auxiliaryTopRightArea, screen.safeAreaInsets.top)
        #if DEBUG
        // `-FrogPetNotch YES`: pretend this screen has a notch (and draw one), to see the frog
        // at home on a display without.
        if UserDefaults.standard.bool(forKey: "FrogPetNotch"), safeTop == 0 {
            let f = screen.frame
            let bar = max(f.maxY - screen.visibleFrame.maxY, PetLayout.fallbackBar)
            let half: CGFloat = 92
            left = CGRect(x: f.minX, y: f.maxY - bar, width: f.width / 2 - half, height: bar)
            right = CGRect(x: f.midX + half, y: f.maxY - bar, width: f.width / 2 - half, height: bar)
            safeTop = bar
        }
        #endif
        return PetLayout.perch(frame: screen.frame, visible: screen.visibleFrame, safeTop: safeTop, left: left, right: right)
    }

    #if DEBUG
    private func drawFakeNotch() {
        guard UserDefaults.standard.bool(forKey: "FrogPetNotch"), let notch = perch.notch else { return }
        let p = fakeNotch ?? {
            let p = NSPanel(contentRect: notch, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.level = .statusBar
            p.ignoresMouseEvents = true
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            p.isReleasedWhenClosed = false
            p.contentView = NSHostingView(rootView:
                UnevenRoundedRectangle(bottomLeadingRadius: 10, bottomTrailingRadius: 10).fill(.black))
            fakeNotch = p
            return p
        }()
        if p.frame != notch { p.setFrame(notch, display: true) }
        p.orderFrontRegardless()
    }
    #endif

    func show() {
        refit()
        panel.orderFrontRegardless()
    }

    func close() {
        timer?.invalidate()
        timer = nil
        panel.orderOut(nil)
        #if DEBUG
        fakeNotch?.orderOut(nil)
        fakeNotch = nil
        #endif
    }

    /// Size and place the panel for what the pet shows now, and pace the pointer timer to
    /// match: slow while nobody is near (only watching for the pointer to come close, and for
    /// old news to fade), fast while its eyes are following.
    func refit() {
        guard let found = find() else { return }
        perch = found
        if pet.bar != perch.bar { pet.bar = perch.bar }
        #if DEBUG
        drawFakeNotch()
        #endif
        let size = PetLayout.size(bar: perch.bar, wing: pet.wing, dropped: pet.dropped.count, chat: pet.chatShown)
        let frame = PetLayout.frame(perch, size: size)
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
        // A display plugged in or the menu bar changing moves the perch; follow it.
        if let found = find(), found != perch { refit() }
        pet.pointer(at: NSEvent.mouseLocation, frame: panel.frame, eye: PetLayout.eye(perch))
    }
}

private final class PetPanel: NSPanel {
    var onBecomeKey: (() -> Void)?
    /// Key only for the message box's text field (`becomesKeyOnlyIfNeeded`): a click on the
    /// frog or a pad never takes the keyboard from the app you're in.
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func becomeKey() {
        super.becomeKey()
        onBecomeKey?()
    }
    /// It hangs in the menu bar: AppKit must not push it down out of it.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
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
        let bar = pet.bar
        let size = PetLayout.face(bar: bar)
        let slot = PetLayout.slot(bar: bar)
        VStack(alignment: .leading, spacing: 0) {
            // Along the menu bar: the frog, hanging by one hand from the edge beside the notch,
            // and its wing (a word, or the newest pad).
            HStack(alignment: .center, spacing: PetLayout.gap) {
                // A real button, so VoiceOver's press pokes it the way a click does. The frog
                // is the app mark with a body (`FrogRig`), wearing the activity pill's moods.
                Button { pet.poke() } label: {
                    FrogRig(mood: pet.mood, pose: .hangOne, grips: [PetLayout.grip(bar: bar)], size: size,
                            animating: pet.awake || pet.mood != .idle, look: pet.gaze)
                        .padding(.leading, PetLayout.boxInset(bar: bar))
                        .frame(width: slot.width, height: slot.height, alignment: .topLeading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Hide Frog Pet") { pet.hide() }
                }
                .help("Message frog")
                .accessibilityLabel("Frog pet")
                if let quip = pet.quip {
                    PetBubble(text: quip).frame(height: PetLayout.chip(bar: bar))
                } else if let pad = pet.brain.pads.first {
                    row(pad).frame(height: PetLayout.chip(bar: bar))
                }
            }
            .frame(height: bar)
            // Below the bar, growing down and away from the middle of the screen: the rest of
            // the pads, then its conversation.
            ForEach(pet.dropped) { pad in
                row(pad)
                    .frame(height: PetLayout.padHeight)
                    .padding(.top, PetLayout.padSpacing)
            }
            if pet.chatShown {
                PetChatPanel(pet: pet)
                    .frame(width: PetLayout.composerWidth, height: PetLayout.composerHeight)
                    .padding(.top, PetLayout.padSpacing)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private func row(_ pad: PetPad) -> some View {
        if pet.replying == pad.id {
            PetReplyField(pad: pad, pet: pet)
        } else {
            PetPadRow(pad: pad, pet: pet)
        }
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

/// The chat that drops from the notch: its one conversation, newest at the bottom, and a
/// field. It is the notch's own black, growing out of it. Hovering the frog peeks at it; a
/// click on the frog or in the field makes it stay. Return sends; Escape or a click on the
/// frog closes it. Clicking back into another app leaves it up.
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
        .background(Color.black, in: Self.shape)
        .clipShape(Self.shape)
        .overlay(Self.shape.strokeBorder(Color.white.opacity(0.12)))
        .environment(\.colorScheme, .dark)
        // Only a chat that was clicked open takes the field: a peek leaves your keys alone.
        .onAppear { focused = pet.composing }
        .onChange(of: pet.composing) { focused = pet.composing }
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
