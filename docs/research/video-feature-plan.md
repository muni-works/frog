# Frog video feature plan

## Product shape

Add a paid, asynchronous Video capability to the macOS desktop agent, initially backed by Wan 2.2 TI2V-5B. V1 produces silent MP4 at 24 fps, 720p, for 5 or 10 seconds; support text-to-video and image-conditioned generation. This is a media job, not a chat completion. The existing Image tool is a pattern for explicit generation and progress, but its base64 image result cannot carry a video job or asset.

## Desktop UX

- User requests a clip in chat; the model invokes `Video` only then. Accept an attached image as the optional starting frame, plus duration, orientation and optional seed. Before submission, show the server quote and available credits; require the existing cloud permission where policy is Ask.
- Return a job ID promptly. Show a transcript video card with queued/running state, stage/progress where available, elapsed time, quote, and cancel. Poll with backoff (SSE optional); persist job IDs so the card reconnects after restart. Do not block a tool call for the full inference duration.
- On success, fetch MP4 to a bounded local temp file and show native playback/poster plus prompt/model/seed metadata. Offer Save and Save to Project; default to project-relative `videos/`, use a sanitized non-overwriting filename and write a JSON metadata sidecar. Keep signed URLs private and short-lived.
- Add a typed video asset/job result through frog-engine protocol and FrogKit, then render it as a transcript visual with AVKit. Current `Item.ToolResult`/`Output` and Swift `ToolResult` carry images, diagrams, presentations or app views, but no video asset or resumable job state; this needs an explicit protocol extension, not MP4-in-text/base64 or image overloading.

## Tool and model specs

Register `Video` beside `Image` in `crates/frog-engine/src/tools`. Validate and bound all arguments, enforce workspace sandbox on saves, emit progress, and return a job/result reference. Suggested initial schema:

```json
{
  "prompt": "string (1–4000 chars)",
  "image": "optional attached image reference",
  "duration_seconds": 5,
  "size": "1280x720",
  "seed": 123,
  "save_to": "optional project-relative directory; default videos/"
}
```

Allow only 5 or 10 seconds, `1280x720` or `720x1280`, nonnegative integer seed, and no unknown fields. Upload image bytes via a bounded authenticated asset-upload flow; do not accept arbitrary model-supplied remote URLs. State clearly that the tool incurs a charge and never invoke it without the user's request. Result metadata should include job ID/status, progress, quote/final charge, fetched path, codec, dimensions, fps, seed and pinned model revision.

Expose `cloud/wan-2.2` (“Wan 2.2 TI2V-5B”) as a video-generation model with text and image conditioning, not as a conversation LLM. The existing catalog describes chat input modalities and token input/output prices; add task/output-media and non-token price metadata, or maintain a focused media-model catalog. Represent price as USD per generated second, initially proposed at $0.20/s (5s=$1, 10s=$2); display the server quote rather than hardcoding client pricing.

## Frog Cloud contract

Use authenticated, versioned async endpoints, separate from synchronous chat/image calls:

- `POST /v1/videos` with idempotency key and `{model,prompt,duration_seconds,width,height,fps,seed,input_asset_id?}`. Return `202` with `{id,status,created_at,estimate:{amount,currency,unit},credits:{available,reserved}}`.
- `GET /v1/videos/{id}` returns status (`queued|running|succeeded|failed|cancelled`), stage, nullable progress in 0–1, timestamps, estimate, charge, error and result. Polling is baseline; optional `GET .../events` SSE supports reconnect via `Last-Event-ID`.
- `POST /v1/videos/{id}/cancel` is best-effort/idempotent. `GET /v1/videos/{id}/content` streams MP4 or returns a short-lived signed URL only after authenticated fetch. Never put bearer credentials in URLs or send video bytes to the LLM.
- Result metadata: asset ID, content type/size, duration, dimensions, fps, seed, model revision and expiry. Check ownership on every operation; bound prompt, input size, dimensions, duration, concurrency and retention. Return typed insufficient-credit/limit errors before work. Reserve the quoted amount on submit; settle actual generated duration on success and release reservation on failed/cancelled work. Expose balance/ledger through Frog Cloud billing; show balance and quote before submit and final charge on completion. Infrastructure failures are nonbillable.

## Reference prototype before Tang

Run the pinned official Wan2.2 TI2V-5B PyTorch recipe or Diffusers pipeline on a compatible local GPU or disposable hosted GPU. Put it behind the same async job contract, with temporary/object storage and ffmpeg MP4 encoding. Validate one 5-second 720p text prompt and one image-conditioned prompt; measure VRAM, cold/warm latency, decode share, output validity, reproducibility and actual cost. Compare a small blind set with one paid API before settling price/quality assumptions. No Tang video kernels are needed for this prototype; defer a Rust/in-process port until measured quality and economics justify it. Audit encoder/dependency licenses as well as Wan's Apache-2.0 model license.

## Ordered steps

1. Specify/mock async API, idempotency, ownership, cancellation, retention, credit reservation/settlement and server quote flow.
2. Run pinned Wan reference pipeline locally or on hosted GPU; measure quality, latency, memory, failures and cost; compare outputs blind.
3. Build thin hosted adapter: input upload, queue, status/SSE, MP4 storage/fetch and billing hooks; exercise retries and credit release.
4. Add Video tool validation and async job tracking/progress in frog-engine; persist job references for session recovery.
5. Extend Rust/Swift event and result protocols; add playable transcript card, progress, cancel/retry, save-to-project and metadata sidecar.
6. Add Wan media-model metadata plus quote/credit UI, keeping it out of the chat model picker.
7. Dogfood text/image jobs, restart recovery, sandboxed saving and credit edge cases; tune limits/pricing from measured use.
8. Reassess Tang kernels and any larger model using measured quality/economics.
