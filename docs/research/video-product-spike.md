# Frog video product spike

**Date: 2026-10-21.** Research only: no GPU run, spend, or commits. Cost estimates are planning figures, not measurements. The 5-second 720p target is 121 frames at 24 fps.

## 1. License gates

| Model | Relevant clause and practical effect |
|---|---|
| **Wan 2.2 TI2V-5B and 14B** | Model card says **“Apache 2.0 License”**; Apache-2.0 permits commercial use subject to license conditions/notice. 5B card: [license statement](https://huggingface.co/Wan-AI/Wan2.2-TI2V-5B); 14B card: [Wan2.2-I2V-A14B](https://huggingface.co/Wan-AI/Wan2.2-I2V-A14B). This is model weight licensing; audit bundled encoders/dependencies separately. |
| **LTX-2.x** | **“2. Grant of License”**: worldwide, royalty-free limited grant, but entities with **annual revenues of at least $10,000,000** must obtain a paid commercial use license under a separate **“Commercial Use Agreement”**. Section 1 Entity aggregates subsidiaries, affiliates and commonly controlled entities for threshold. Section 3 expressly permits hosting for third parties/SaaS under conditions. Lightricks does not publish a price in this agreement; commercial entities must contact Licensor. Applies to all LTX-2 versions from Jan. 5, 2026 and future releases under it. [License §§1–3](https://github.com/Lightricks/LTX-2/blob/main/LICENSE-2). |
| **HunyuanVideo-1.5** | Preamble says agreement **“does not apply in the European Union, United Kingdom and South Korea”**; §1(l) **“Territory”** defines worldwide excluding EU, with the further exclusions stated in the preamble. §2 grant and §5(c) restrict use/distribution/output to the Territory. US is included; EU/UK/South Korea use and serving are excluded absent separate permission. See [official LICENSE](https://huggingface.co/tencent/HunyuanVideo-1.5/blob/main/LICENSE). |

## 2. Cost per 5-second 720p clip

Published timings do not provide apples-to-apples H200 runs for these exact settings. Model GPU cost as `elapsed seconds × assumed H200 rental $/hour ÷ 3600`, using **$4/hour** as a transparent planning rate (replace with actual reserved/spot price). For Wan 5B: official card says **<9 min on a single consumer GPU**, 5s 720p; use **540s as conservative ceiling**. Since H200 is faster but not directly benchmarked on this run, use 3–9 min as a loose planning band: **$0.20–$0.60**. For Wan 14B: no directly comparable published 5s/720p single-H200 runtime was found; official repo timing tables are hardware/config-specific. Use **8–20 min planning allowance**, explicitly unverified: **$0.53–$1.33**. HunyuanVideo-1.5’s published 8-step 480p distilled timing is on RTX 4090 and is not a 720p comparison; no confident cost estimate. [Wan official card](https://huggingface.co/Wan-AI/Wan2.2-I2V-A14B), [Wan repository benchmark/config notes](https://github.com/Wan-Video/Wan2.2).

| Closed service (current published price checked 2026-10-21) | Per-second equivalent | Approx. 5s |
|---|---:|---:|
| Google Veo 3.1 Lite, 720p video-only | $0.03 per generated unit (not explicitly duration-priced on current price table) | **Not directly comparable**; unit is a generation, not a second. |
| Google Veo 3.1, video-only | $0.20/count; audio+video $0.40/count | **Not directly comparable**; billed per count. [Google price table](https://cloud.google.com/gemini-enterprise-agent-platform/generative-ai/pricing) |
| Runway Gen-4.5, 720p | **$0.12/s** | **$0.60**. [Runway API](https://dev.runwayml.com/) |
| Kling 3.0 | Current official pricing is credits/sec and varies by mode; published 720p API notices state **0.8 units/s**, without a stable USD/unit exchange on the pricing page | USD conversion not stated; [Kling API pricing](https://kling.ai/document-api/pricing/base/video), [rate notice](https://kling.ai/document-api/apiReference/updateNotice?date=2026-02-11). |
| OpenAI Sora | **No current purchasable API comparator located**; public Sora API documentation remains discoverable but availability/pricing not verified for this date | Excluded from price math. |

The raw H200 inference estimate is not the sell price: it omits GPU idle/cold-start utilization, host CPU/RAM, storage/egress, retries, and queue overhead. The 5B economics are near Runway’s list price at a $4/H200-hour assumption, but only if utilization is high and output success rate is good. Price benchmark is a service offering, not raw compute parity.

## 3. What tang needs

Tang already has a resident Qwen text encoder + **2D DiT + image VAE + Euler scheduler** image pipeline, model fingerprinting, serialized generation worker, queue/backpressure, SSE progress, and image response encoding (`crates/tang-llm/src/image_pipeline.rs`, `image_server.rs`). Reuse: device abstraction, safetensors/model loading patterns, GEMM/norm/RoPE primitives, model residency and frog discovery/queue patterns.

Missing for Wan video:

- **Video DiT:** 3D/temporal patchification, temporal RoPE/position handling, conditioning paths, classifier-free guidance, and attention over spatiotemporal tokens. For TI2V-5B the high-compression patchified latent is roughly `121/4 × 720/32 × 1280/32` tokens, before batch/CFG effects; attention and intermediate memory dominate.
- **VAE:** Wan video VAE is temporally causal with `4×16×16` compression and separate encode/decode semantics. Existing image VAE is spatial-only; implement temporal convolutions/causal padding and chunk-safe decode.
- **Scheduler:** Wan’s flow-matching/shifted schedule and timestep conventions are not interchangeable with current image Euler. Implement the exact scheduler/config and compare latent outputs against reference.
- **Conditioning/assets:** UMT5 tokenizer/encoder and image-condition path; image preprocessing, seed/noise layout, frame count/fps, guidance and resolution validation.
- **Product/runtime:** video encoding (MP4/H.264 or WebM), bounded temporary files/object storage, async job IDs/polling or SSE, cancellation at step boundaries, output retention, retries/idempotency, per-second billing, and moderation/abuse limits. Current synchronous image-shaped JSON/base64 response is not suitable for multi-minute video jobs.

**Effort (engineering estimate):** 1–2 weeks for an inference-compatible reference pipeline and weights/config validation; 3–6 weeks for one-GPU optimized 5B path with temporal VAE, MP4 output and async job service; another 4–8+ weeks for quality/performance hardening, batching/queue policy and a 14B expert model (two experts, timestep switch and memory residency). Estimate assumes existing CUDA tensor ops can be extended; it excludes training and does not promise target latency. Hunyuan 1.5 needs a separate custom stack and license-region enforcement; LTX adds audio DiT/VAE/synchronization and commercial-license negotiation.

## 4. Frog tool proposal

Use a single capability tool, backed by a job API. Keep request size small and return a job/result reference, not video bytes to the LLM.

```json
{
  "name": "video_generate",
  "description": "Generate a short video clip from a prompt, optionally conditioned on a starting image.",
  "input_schema": {
    "type": "object",
    "properties": {
      "prompt": {"type":"string","minLength":1,"maxLength":4000},
      "image_url": {"type":"string","format":"uri"},
      "duration_seconds": {"type":"integer","enum":[5,10]},
      "size": {"type":"string","enum":["1280x720","720x1280"]},
      "seed": {"type":"integer","minimum":0},
      "quality": {"type":"string","enum":["standard"],"default":"standard"}
    },
    "required":["prompt","duration_seconds","size"],
    "additionalProperties":false
  }
}
```

Model spec: **`cloud/wan-2.2`**, initially pin Wan2.2-TI2V-5B; unified text-to-video and image-to-video, silent 24fps MP4, 720p, 5/10s, optional seed, no audio in v1. Tool result: `{job_id, status, estimated_cost_usd, poll_url}`; completion includes `{video_url, duration_seconds, width, height, fps, seed, model_revision, expires_at}`. Implement `POST /v1/videos`, `GET /v1/videos/{id}`, and optional SSE progress. Private object URL with expiry; do not return base64 to frog context.

**Price proposal:** charge **$0.20 per generated second** (5s = $1.00; 10s = $2.00), displayed before generation. This is above estimated direct H200 cost and Runway Gen-4.5’s $0.12/s, with headroom for underutilization/retries and differentiated self-hosted control; revisit after measured latency, kept-clip rate and actual GPU-hour cost. Failed infrastructure jobs are not billable; user-requested generations that complete are billed even if subjectively discarded.

## 5. Recommendation

Prototype **Wan2.2-TI2V-5B** as the only first implementation: permissive Apache model license, unified T2V/I2V, 720p target, and substantially simpler than the 14B two-expert path. Before committing engineering beyond a reference run, measure exact H200 latency and VAE decode share, and compare blind outputs against one paid API. Keep 14B as a quality challenger only if the 5B quality gap matters. Do not select LTX until the company’s aggregated revenue eligibility and paid-license quote are settled; do not offer Hunyuan 1.5 to EU/UK/South Korea users. Recommend video as a **separate asynchronous paid tool**, not an extension of chat/image inline generation.

### Source notes

- [Open video survey and model cards / architecture source list](open-video-survey.md)
- [Wan 2.2 official repo](https://github.com/Wan-Video/Wan2.2) · [TI2V-5B card](https://huggingface.co/Wan-AI/Wan2.2-TI2V-5B) · [A14B card](https://huggingface.co/Wan-AI/Wan2.2-I2V-A14B)
- [LTX-2 license](https://github.com/Lightricks/LTX-2/blob/main/LICENSE-2) · [HunyuanVideo-1.5 license](https://huggingface.co/tencent/HunyuanVideo-1.5/blob/main/LICENSE)
- [Google Veo API pricing](https://cloud.google.com/gemini-enterprise-agent-platform/generative-ai/pricing) · [Runway developer pricing](https://dev.runwayml.com/) · [Kling API pricing](https://kling.ai/document-api/pricing/base/video)
