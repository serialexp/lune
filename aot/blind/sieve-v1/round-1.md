# Sieve v1 — first requests, 2026-12-26

[Packet](TASK.md) and [operator reference](README.md) frozen at `161f1f08`.
One checked `just --no-deps trial-{claude,agy,grok,codex} sieve-v1` invocation
per route, using the tested CLI. All archived prompts contained the same task
and header; agy and Grok also received the standard text-only wrapper.
Private archive `~/Projects/sieve-v1-trial-runs/<provider>-r1/`. No retries,
repairs, revisions or synthesis. No entry reached timing in any of the 14
regions; no paired comparison, ranking or speed inference is possible.

| Route | Source SHA-256 prefix | Outcome |
|---|---|---|
| Claude Opus 5.6, CLI 2.1.354 | `98a1b3e32578` | Zig OutOfMemory under 512 MiB; resource |
| Antigravity 1.6.4, model not reported | `d858e0f8c8e8` | Zig rejected `**` at line 30; build |
| Grok 4.7, CLI 1.0.106 | `bf43d5fe4dcb` | Zig rejected `**` at line 32; build; non-blind |
| Codex CLI 0.172.0 | — | Invalid or failed response; no accepted source |

Reviewed each returned source and submitted its exact fenced bytes to the
isolated score path. Grok mentioned “X rules” absent from the packet, so it
was handled only as a non-blind comparator. Antigravity's memory isolation
cannot be verified; see [operator notes](../README.md). No claims about
why Codex validation failed. The three rejection records bind original
answer digests; the fourth route retains its original validation status.

All three proposed trading compile-time table construction for less work per
call: Claude combined a local sieve with compressed survivor ranks, Antigravity
used packed block counts and local primality tests, and Grok used checkpoints
and a short sieve. These are unverified proposals, not native witnesses.
In particular, the ban on cached call results still needs to be distinguished
from permitted immutable mathematical tables for any surviving revision.
Only fixed failure categories may enter a separately authorized private round.
