# Keeno — Project Status

> Living handoff ledger. Update at the close of each milestone so any fresh thread starts at 100% velocity.

## Current State
- **Phase:** **M1 Complete** (PR #2 merged, `111/111` tests green) → Parallel **M2 · Brain & Sources** (`milestone/m2-brain-sources`, `BEN-71`–`BEN-75`) + **M3 · Native Player Spike** (`milestone/m3-player-spike`, `BEN-76`–`BEN-78`)
- **Repository:** `https://github.com/0xqtpie/keeno` (private during development)
- **Linear Board:** [Keeno (`P-BEN-9`)](https://linear.app/benbenben/project/keeno-2c9ef4952f36) — Team `BENBENBEN` (`BEN`), label `personal`, 26 cards (`BEN-64`–`BEN-89`)
- **Workspace Root:** `/Volumes/SharedStorage/Files/keeno`
- **Blood Toolchain:** `0.0.26` installed at `~/.blood/bin/blood` (`macos-arm64`), verified with native Metal `pkg/ui` `--headless-render`
- **Linear MCP:** Configured for `keeno` project (`https://mcp.linear.app/mcp`)

## Milestones
- [x] **M0 · Workspace & Deps** (`BEN-64`–`BEN-66`, [PR #1](https://github.com/0xqtpie/keeno/pull/1)) — `workspace.blood` (`0.0.26`), 6 `pkg/*` crates, `scripts/gate.sh` (75/75 self-tests), Homebrew `mpv 0.42.0` (`libmpv` API `2.6`), headless Retina Metal PNG verified
- [x] **M1 · Core Domain & Store** (`BEN-67`–`BEN-70`, [PR #2](https://github.com/0xqtpie/keeno/pull/2)) — `keeno.core` (`caps: []`, models/ranker/shuffle/recs/OKLCH color worlds + `verify` property tests) + `keeno.store` (11 `bsqlite` WAL tables, `0600` perms, monotonic open timeout, multi-threaded concurrency tests; `111/111` tests green)
- [ ] **M2 · Brain & Sources** (`BEN-71`–`BEN-75`) — `keeno.net` (`NSURLSession`), Stremio addons, TorBox, TMDb, Letterboxd, SSD scanner, HTTP/SSE server
- [ ] **M3 · Native Player Spike** (`BEN-76`–`BEN-78`) — `keeno.player` (`libmpv` `vo=gpu-next` + `keeno_mpv_layer.m` `CAMetalLayer` sublayer, XDR EDR, DSP)
- [ ] **M4 · Native Mac Cinema UI** (`BEN-79`–`BEN-82`) — `keeno.mac` Editorial Nocturne Metal app + headless PNG visual gate
- [ ] **M5 · Mobile PWA & Match** (`BEN-83`–`BEN-85`) — Embedded `/remote` PWA, Tonight's Pick WS matchmaker, Throw Live URL, `ffmpeg -c:v copy` Watch Here
- [ ] **M6 · Hardening & Launch Prep** (`BEN-86`–`BEN-87`) — Speculative pre-warmer, rolling LaCie SSD cache, `launchd`, public docs & secret audit
- [ ] **Phase 2 · TV & Sommelier** (`BEN-88`–`BEN-89`) — AI Film Sommelier, optional YouTube module, `keeno-tv` Android TV / Fire TV

## Host Environment Notes (Mac mini Apple Silicon)
- Installed: `blood 0.0.26`, `mpv 0.42.0_1` (`libmpv` API `2.6`, `libplacebo 7.387.0`, `molten-vk 1.4.2`, `libass`), `ffmpeg`, `yt-dlp`, `sqlite`, `gh` (`0xqtpie`, SSH).
- Blood local docs for agents: `~/.blood/default/share/skill/SKILL.md` and `blood guide <topic>`.

## Known Quirks & Decisions
- `pkg/tls` / `pkg/http.tls` in Blood `0.0.26` are unaudited pre-alpha → all outbound authenticated HTTPS goes through `keeno.net.HttpsClient` (`NSURLSession` via `pkg/objc`).
- Runtime traps in Blood exit `101` → enforce `fails { ... }`, `.get_view`/`.get_cloned`, `std.SecureMap`, and `launchd` `KeepAlive`.
- `keeno-mac --headless-render <png>` requires `--frames 3` (without `--frames`, `pkg/ui` polls indefinitely and writes no PNG).
- `ui.FACE_TABULAR_MONO` renders as sans in Blood `0.0.26` on macOS — use `ui.FACE_MONO` for monospaced telemetry; `border_w` is in points (`0.5` = 1 physical Retina pixel).
- `ui.app` requires `ui` as a direct dependency first (adding `ui.app` alone is refused); empty workspace members fail workspace-wide `check`/`test`/`map`.
- Blood `0.0.26` syntax notes: `@derive(std.Clone)` is rejected (cloning is automatic); layer slice params use `x: [T]` (not `view x: ...`); `[str]` has no `.get_view` (use `Vec<str>`); `ui.app.run` `on` callback takes `mut cmds` with no return value (follow `blood guide ui`, not `pkg/ui` README).
- Harmless `ld` warning when linking Homebrew `libmpv` (built for macOS 26.0 while Blood targets 15.0).
- `bsqlite` quirks: WAL is native, but `PRAGMA foreign_keys = ON` must be set per connection; `busy_timeout` applies per statement and cannot be set until a connection opens, so `Store.open` spends one 5s monotonic deadline across retries, pragmas and migration (each statement waits at most 100ms, because two first-time openers can deadlock until one lets go); new DB files default to `0644` (we force `0600` on the DB and its sidecars at every open); subqueries inside `INSERT ... VALUES` are unsupported (use `INSERT ... SELECT ... WHERE EXISTS`); `EXPLAIN`, `WITH RECURSIVE`, and most correlated subqueries are unsupported.
- Sharing state with HTTP workers (Blood `0.0.26`): a struct marked `linear` is never `Shareable`, so `keeno.brain.api.State` is a plain struct that must still be closed; a layer can borrow such state only from a borrowed parameter, not from a local, hence `run_until_signal` in `pkg/brain/server.blood`.
- `keeno-brain` reads the TMDb read access token from `$TMDB_BEARER_TOKEN`. Titles found by the folder follower get their details and artwork at the next `POST /api/v1/sources/sync`, 200 titles at a time.
- `color` package keeps OKLab conversion private in `0.0.26` (`keeno.core.color_world` implements the published OKLab matrices and cross-checks against `color.parse_oklch`).
- `design/` contains early HTML visual explorations (`visual-directions.html`, `visual-directions-v2.html`) and local poster assets; do not ship copyrighted film posters in public release builds.

## Next Step
1. Fan out **M2 (`BEN-71`–`BEN-74`)** on `milestone/m2-brain-sources` AND **M3 (`BEN-76`–`BEN-77`)** on `milestone/m3-player-spike` simultaneously across disjoint lanes (`pkg/net` + `pkg/brain` vs `pkg/player`).
2. Wire `BEN-75` (`keeno-brain` HTTP/SSE server) and `BEN-78` (frosted OSD + Mini-Player + 0-idle-wakeup proof), open PR #3 & PR #4, and run Astra 6.3 review loops.
