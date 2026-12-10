# frog dogfood gap list — move ops into frog by Oct 22 midday — frog mgr, 2026-10-21 eve

Already there (no work): multiple-choice Ask tool + clickable cards; permission modes (default /
accept-edits / auto classifier / yolo) + prompts surfaced in app; MCP stdio+HTTP, reads .mcp.json
and (opt-in) ~/.claude.json servers; WebFetch; WebSearch (needs a backend key); terminal panes;
CLAUDE.md/AGENTS.md + rules + skills; per-session model + mid-session switch; titles (auto needs
Apple Intelligence), pin/archive; JSONL session logs + resume; Present tool (tables, charts, steps).

## MUST for tomorrow (building now)
| # | gap | today | agent |
|---|---|---|---|
| 1 | Sub-agents on a different model (Coder-Next) that can write, run in background, notify parent | Task is read-only, synchronous, parent's model | A (engine) |
| 2 | Background Bash jobs + completion notice + Monitor/wait-until | Bash blocks ≤600 s; nothing wakes the model | A (engine) |
| 3 | Session↔session messaging (send/list/queue/idle notice) + start-session tool, optional own worktree | missing entirely | B (engine protocol + app broker) |
| 4 | Opus as manager: Anthropic thinking/effort param; Claude via Vercel with real prompt caching; Opus 5.5 in picker | no thinking param; Vercel path has no cache_control | C (providers) |

## NICE (after tomorrow)
- Always-on headless host (sessions survive app quit; today they die with the app) — workaround: keep Frog.app open
- MCP OAuth (Slack/Notion/Linear/RunPod-hosted) — workaround: header tokens / CLIs via Bash
- User-defined sidebar groups (today: auto per project folder)
- Allow/deny permission rules beyond allow_bash; model-callable memory write; send-arbitrary-file tool; HTML widgets
- Auto-resume of a turn interrupted by a crash (today: cancelled cleanly, transcript kept)

## Gateway (zest)
Internal key ready; always-on needs Cam's cost OK (~$127/day 1×H200, $213/day 2×); 64k context pending test.
