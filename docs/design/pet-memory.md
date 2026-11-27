# Pet memory: one conversation for months

The Mac app's pet is one plain chat (`--chat`), created once and resumed forever with
`-r <id>`. Its history will outgrow any window, and the people who keep it local run it on
4B–8B models (a few thousand to tens of thousands of tokens) or Apple's on-device model
(8,192 per the profile; `SystemLanguageModel.default.contextSize`, which the sidecar logs at
start). This note is what the engine already does about that, what was missing, and what to
build next.

## What the engine does today

Every session, chats included, already keeps itself inside the window. Nothing about it is
coding-only.

- **Staged fitting** (`crates/frog-engine/src/context.rs:1-38`): prune old tool output from
  60% of the window down to 45% (no model call), summarize past 80% (`COMPACT_AT`), and before
  any call past 85% (`HARD_LIMIT`) summarize regardless. Run before every model call by
  `fit_context` (`engine/window.rs:668`), from `engine/turn.rs:575-583`. A chat has no tool
  output to prune, so for the pet it goes straight to summarizing.
- **Summarizing** (`engine/compact.rs:126`, `compact`): the model writes a summary of the
  history (whole, or map-reduce in window-sized parts when the history is bigger than the
  window, `summarize`), followed by a pinned record of the user's own inputs kept verbatim
  (`context::pinned_record`, budget an eighth of the window). The history is replaced by that
  one message.
- **Durable**: the replacement is written to the log as `Record::Reset`
  (`session.rs:121`, `engine/mod.rs:2542`), so a resume replays from the latest summary, not
  from the first message. The app still shows the full log; the model sees summary plus what
  followed it.
- **At the limit**: if the request is refused as too long anyway, the turn compacts and
  retries once (`engine/turn.rs:617-655`); a second refusal, or a failed summary, ends the
  turn with `Event::CompactionFailed` and a line saying nothing was lost.
- **Window known per model**: from the server where it reports one, else the profile
  (`engine/window.rs:460`, `resolve_window`). Apple's is hard-coded at 8,192
  (`config.rs:736-742`); below 16k the prompt trims itself (`engine/project.rs:201`) and a chat
  on a small model gets no tools.
- **Memory**: `/remember` notes are indexed in every system prompt, sized to the model (~400
  tokens for small ones; `docs/reference.md`, Memory). Compiled memory
  (`docs/design/compiled-memory.md`) only exists on a tang server with a memory layer.

So "rely on existing compaction" is mostly already true. Two things kept it from working for
the pet:

1. **Apple's overflow wasn't recognised.** The overflow check (`HttpError::context_overflow`,
   `provider/mod.rs:269`; `is_overflow`, `engine/compact.rs:26`) matches phrases like
   "context window". The frog-apple sidecar says "leaving no room for a reply in the context
   of 8192" (`sidecars/frog-apple/Sources/frog-apple/main.swift:157`), and FoundationModels'
   own error prints as `exceededContextWindowSize(…)`, no space. Neither matched, so when the
   estimate ran low (it's chars/4 until a server count calibrates it, and the on-device
   tokenizer is denser than that for some text) the turn failed with a raw error instead of
   compacting and retrying. **Fixed** (below).
2. **The summary prompt is for coding.** `COMPACT_PROMPT` asks for Task, Done (file paths),
   Code details, Errors, In progress. On a chat that's headings a small model fills with
   invention, and "detailed" is the wrong length for a summary that must leave room in 8k.
   **Fixed**: a chat uses `CHAT_COMPACT_PROMPT`: about the user, ongoing things, recent
   exchanges, short bullets.

## The options

**A. Existing compaction, as is (now fixed).** Cost: nothing new. Each time the window fills
the summary is re-summarized together with what followed, so over months facts erode
(summary-of-summary drift), and on 8k each compaction leaves maybe 1–2k of summary. Fine for
weeks, lossy for months. Also a compaction is one model call over the whole window, a few
seconds on-device; it happens about once per window's worth of chat.

**B. Rolling summary plus the last N turns.** Keep the last few exchanges verbatim and
summarize only the older part, so the pet never "forgets what you just said". The engine
nearly does this already: `pinned_record` keeps the user's inputs verbatim, but not the
pet's replies. Cost: a change in `compact` to split `conv.messages` at a turn boundary and
summarize only the head (the parts machinery in `summarize` already works on slices). Medium;
touches the shared compaction path, so it should be a chat-only branch first.

**C. Durable facts in the engine's memory.** The real cure for drift: facts ("name is Sam",
"has a dog called Moss") written once to the global memory folder (a chat's `/remember`
scope, `memory.rs`) are in every system prompt, independent of compaction, and editable by
hand. Cost: a way to write them. Either the model does it (a `Remember` tool; but a chat on a
small model gets no tools, because Apple's model called one every turn), or the engine does
it during compaction: ask the summary call for a "facts" section too, parse it, upsert notes.
The second suits small models (one extra section in a call that already happens, no tool
discipline needed). The index is ~400 tokens on a small model, so facts must be few and
short; they'd compete with the user's own notes, so they want their own file/tag
(`pet` notes) and a cap. Medium.

**D. A per-session context budget for the pet.** Compact at a smaller budget than the
window (say 4k of an 8k or 32k window) so prompts stay fast and the summary is refreshed
often. Cost: small, a field on the session or an option (`--budget`) read where `self.window`
feeds `fit_context`. But on Apple it changes nothing (the window is already small), and on a
bigger model it trades recall for speed; worth it only once A–C keep the important bits.

## Recommendation

A now (done), then C, then B.

- **Done in this change**: Apple's overflow messages count as overflow (compact and retry
  instead of failing), and a chat compacts with a short, person-shaped prompt. Ordinary
  project sessions are unchanged; every `--chat` session gets the chat prompt, which is what
  a chat wants anyway.
- **Next, in the engine (C)**: in `compact` for a chat, have `CHAT_COMPACT_PROMPT` end with
  a `Facts:` list; split it off the summary and upsert each line as a note in the global
  memory under a `pet` tag (`memory.rs`, reusing `/remember`'s redaction and file format),
  capped at ~20 lines, oldest dropped. Facts then live in the system prompt, outside the
  history, and survive every later compaction. Files: `engine/compact.rs`, `engine/mod.rs`
  (prompt), `memory.rs`, tests in `engine/tests_compact.rs`.
- **Then (B)**: keep the last 2–3 exchanges verbatim through a chat's compaction.

## Mac side (not changed here)

Nothing is required: the pet already runs `--chat`, so it gets both fixes. Two things would
help, for whichever session owns `Pet.swift` / `PetChat.swift`:

- Render `Event::Compacted` in the pet's bubble view as a quiet "tidied up its memory" line
  (or nothing), not as a coding-transcript receipt; the receipt's file list is empty for a
  chat.
- On `Event::CompactionFailed` the engine's suggestion is "start a new session from this
  one's summary", which the pet must never do (it's the one permanent conversation). Show
  "try a bigger model" instead, and don't offer the carry-forward rescue
  (`Op` documented at `protocol.rs:292`).

## Not verified

- Not run against the real Apple model: the error strings are taken from the sidecar source
  and FoundationModels' documented error case; `contextSize` on current macOS may be 4,096 on
  some devices, in which case the hard-coded 8,192 compacts late and leans on the (now
  working) overflow retry. The sidecar could report `ctx` in `/v1/models` so the profile
  needn't guess.
- How well a 3B on-device model writes the chat summary over many generations.
