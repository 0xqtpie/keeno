# AGENTS.md — Keeno Software Factory

This document defines how humans and AI agents build, review, track, and ship **Keeno** (a self-hosted 4K HDR home cinema written in **Blood `0.0.26`**). Read this and [`SPEC.md`](./SPEC.md) before starting any task.

---

## 1. Golden Rules for Blood `0.0.26` (Read First!)

Blood is a pre-alpha systems language (`0.0.26`). **Never guess syntax or standard library APIs from memory.**

1. **Ground before coding:** Before writing or editing any `.blood` file, read the local toolchain skill and relevant guides:
   - `~/.blood/default/share/skill/SKILL.md`
   - `blood guide packages`, `blood guide ffi`, `blood guide ui`, `blood guide effects`, `blood guide traps`, `blood guide style`
2. **Inspect real APIs:** Use `blood map --sig '<pkg>.*'` and `blood show --docs <sym>` rather than inventing methods.
3. **Never hand-roll what Blood already ships:** Prefer first-party `.Blood` packages (`bsqlite`, `sql.sqlite`, `http`, `cache`, `schedule`, `config`, `fuzzy`, `image`, `color`, `kmeans`, `motion`, `log`, `walk`, `watch`, `ui`, `ui.app`, `ui.desktop`, `objc`, `abi`, `verify`).
4. **Fast inner loop vs. Finish gate:**
   - Iterate with `blood test` (sub-second incremental checks).
   - Before marking any task `In Review`, run `./scripts/gate.sh` (which runs `blood check`, `blood test`, `blood lint`, plus safety checks).
5. **Security & Trap Discipline:**
   - **Never use `pkg/tls` / `pkg/http.tls` for authenticated requests or secrets.** All outbound HTTPS (TorBox, Stremio addons, TMDb, Letterboxd, LLM keys) MUST go through `keeno.net.HttpsClient` backed by macOS `NSURLSession` (`pkg/objc`) and swapped with `FakeHttps` in tests.
   - **Never let an HTTP handler or parser trap.** Traps exit the process (`exit 101`). Use explicit `fails { ... }`, `.get_view` / `.get_cloned` (never unchecked `[i]` on untrusted slices), and `std.SecureMap` for untrusted JSON/HTTP maps.
   - **Zero hardcoded secrets.** Never commit API keys, TorBox tokens, AIOStreams URLs, or personal credentials. Wrap secret config values in `std.Redacted`.
   - **Keep `keeno.core` pure (`caps: []`).** Zero filesystem, network, clock, or FFI access in `keeno.core`.

---

## 2. Linear Kanban + GitHub PR Workflow

We use **Linear** as the real-time Kanban board and **GitHub PRs** (`0xqtpie/keeno`) as the single source of truth for code diffs and visual evidence.

### Branch & PR Structure
- **One feature branch + one GitHub PR per milestone** (or per independent parallel lane on large milestones):
  - Example: `milestone/m0-workspace`, `milestone/m1-core-store`, `milestone/m3-player-spike`, `milestone/m4-mac-ui`.
  - Include the Linear issue identifier(s) in branch names and PR descriptions (e.g., `Closes KEE-12`) so Linear auto-links PRs.
- **Granularity:** Keep Linear issues meaningful (~3–6 tasks per milestone, never noisy micro-tickets).

### Real-Time Status Transitions (Every Agent Owns Its Cards)
Every agent (orchestrator or delegated subagent) working on a Linear issue MUST move its own assigned card(s) through the board in real time via the `linear` MCP server:

1. **`Backlog` / `Todo` → `In Progress`:** Immediately when starting work on the task.
2. **`In Progress` → `In Review`:** Only after:
   - `./scripts/gate.sh` passes locally,
   - commits are pushed to the milestone feature branch,
   - the GitHub PR description/comment is updated with test output and **visual evidence** (for any UI, layout, color, or playback task), and
   - a brief comment with the PR link is added on the Linear issue if helpful.
3. **`In Review` → `Done`:** After review sign-off and PR merge into `main` (and `STATUS.md` is updated).

### Visual Evidence Standard (In GitHub PRs)
Every PR touching UI, color worlds, typography, or playback MUST include concrete visual proof in the PR description/comments:
- **Native Metal UI (`keeno.mac`):** Real Retina PNGs produced by `keeno-mac --headless-render` (e.g., `home.png`, `dossier.png`, `channels.png`, `osd.png`).
- **Playback (`keeno.player`):** Frame-pacing / CPU telemetry log (`< 10%` CPU on Apple Silicon, `0` idle `CADisplayLink` wakeups with OSD hidden) + screenshot or short clip.
- **Web/PWA (`/remote` & Matchmaker):** Viewport screenshots (iPhone + desktop) and live WebSocket flow verification.

---

## 3. Modular Lanes & Parallelism

Once `keeno.core` types are locked, independent lanes can run in parallel using isolated worktrees (`isolation: "worktree"`). Within a single lane or package, prefer a single writer (`isolation: "shared"`).

| Lane | Packages | Focus |
| :--- | :--- | :--- |
| **Lane A · Core & Store** | `keeno.core`, `keeno.store` | Pure domain models, stream ranker, anti-repeat shuffle, recs scorer, OKLCH color worlds, `bsqlite` WAL |
| **Lane B · Brain & Sources** | `keeno.net`, `keeno.brain` | `NSURLSession` HTTPS effect, Stremio addons, TorBox, TMDb, Letterboxd, HTTP/SSE/WS, pre-warmer, SSD cache, `/remote` PWA |
| **Lane C · Native Player** | `keeno.player` | `libmpv` C FFI + `keeno_mpv_layer.m` `CAMetalLayer` sublayer (`vo=gpu-next`, VideoToolbox, XDR EDR, `lavfi` DSP) |
| **Lane D · Native Mac UI** | `keeno.mac` | Editorial Nocturne Metal UI (`pkg/ui`), true aspect-ratio frames, Per-Film Color Worlds, Mini-Player, frosted OSD |

---

## 4. Multi-Model Roles & Review Circuit Breaker

- **Orchestrator (Neon 4):** Owns `SPEC.md`, `AGENTS.md`, `STATUS.md`, Linear task breakdown, PR creation/merges, running `./scripts/gate.sh`, inspecting visual artifacts, and triaging review feedback.
- **Primary Builder (Opus 5.6):** Default implementation workhorse across all Blood packages, tests, and everyday UI.
- **Design & Taste Lead (Fable 5.2):** Guides UI/motion craft on `keeno.mac` and `/remote`, visually reviews `--headless-render` PNGs before UI milestones close, and cuts bloat.
- **Senior Systems Reviewer & Specialist (Astra 6.3):** Read-only milestone reviews targeting real failure modes (Blood traps, `NSURLSession` secret isolation, Obj-C/FFI memory lifetimes, concurrency races). Narrow code-write escape hatch if Opus stalls on Metal/`CAMetalLayer`/`libmpv` FFI or compiler/linker bugs.
- **Fast Sweep Specialist (Sol 6.2):** Parallel audits before release (secret leaks, unchecked `[i]` indexing, `std.SecureMap` usage).

### Review Rules (Anti-Bloat)
- Every review finding MUST state: **"How would a real user hit this?"**
- Cap review loops at **1–2 passes** per milestone. Fix real bugs and ship; ignore speculative/hypothetical bike-shedding.

---

## 5. Design & Performance Invariants (Do Not Regress)

1. **Editorial Nocturne only:** Swiss hairline grid (`02 HU`) + nocturnal dark-room cinema (`04 KEENO`). No generic rounded-card streaming templates, no bright white/cream glare slabs.
2. **Per-Film Color World WCAG guarantee:** Derived `ground` stays dark-room safe (`L* 6%–10%`); derived `ink_accent` passes WCAG AA (`>= 4.5:1`) against `ground`.
3. **True aspect-ratio framing:** Hero frames conform to the film's real aspect ratio (`1.37:1`, `1.85:1`, `2.39:1`, etc.) with original-language title pairing when distinct.
4. **SDR Chrome / XDR Film contrast:** UI chrome stays strictly in reference SDR; only video/film imagery unlocks Apple XDR EDR headroom.
5. **Zero idle wakeups during playback:** Once player OSD fades out (2s), `pkg/ui`'s `CADisplayLink` pauses completely while `libmpv` paces video uninterrupted.
6. **Felt speed target:** Speculative pre-warming and local artwork/SSD caching aim for `< 1s` from Play to first frame on cached TorBox/local sources.

---

## 6. Continuity Between Threads (`STATUS.md`)

At the end of every milestone (and before handing off to a new thread), update [`STATUS.md`](./STATUS.md) with:
- Active milestone & linked GitHub PR / Linear project status,
- Exact commands verified working on this Mac mini,
- Any Blood `0.0.26` or `libmpv` quirks discovered (so future agents never hit the same wall twice), and
- The concrete next action.
