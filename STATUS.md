# Keeno — Project Status

> Living handoff ledger. Update at the close of each milestone so any fresh thread starts at 100% velocity.

## Current State
- **Phase:** **Phase 1 Complete (M0–M6 Shipped!)** — PRs #1–#7 merged into `main`, `399/399` Blood tests green, Linear `BEN-64`–`BEN-87` all `Done`. Ready for live daily-driver household testing with real Stremio/TorBox/Letterboxd sources!
- **Repository:** `https://github.com/0xqtpie/keeno` (private during development)
- **Linear Board:** [Keeno (`P-BEN-9`)](https://linear.app/benbenben/project/keeno-2c9ef4952f36) — Team `BENBENBEN` (`BEN`), label `personal`, 26 cards (`BEN-64`–`BEN-89`)
- **Workspace Root:** `/Volumes/SharedStorage/Files/keeno`
- **Blood Toolchain:** `0.0.26` installed at `~/.blood/bin/blood` (`macos-arm64`), verified with native Metal `pkg/ui` `--headless-render`
- **Linear MCP:** Configured for `keeno` project (`https://mcp.linear.app/mcp`)

## Milestones
- [x] **M0 · Workspace & Deps** (`BEN-64`–`BEN-66`, [PR #1](https://github.com/0xqtpie/keeno/pull/1)) — `workspace.blood` (`0.0.26`), 6 `pkg/*` crates, `scripts/gate.sh` (75/75 self-tests), Homebrew `mpv 0.42.0` (`libmpv` API `2.6`), headless Retina Metal PNG verified
- [x] **M1 · Core Domain & Store** (`BEN-67`–`BEN-70`, [PR #2](https://github.com/0xqtpie/keeno/pull/2)) — `keeno.core` (`caps: []`, models/ranker/shuffle/recs/OKLCH color worlds + `verify` property tests) + `keeno.store` (11 `bsqlite` WAL tables, `0600` perms, monotonic open timeout, multi-threaded concurrency tests; `111/111` tests green)
- [x] **M2 · Brain & Sources** (`BEN-71`–`BEN-75`, [PR #3](https://github.com/0xqtpie/keeno/pull/3)) — OS-native `NSURLSession` (`keeno.net.Live`), Stremio parallel racer + TorBox (`SharedRaces` + `race_to_play`), TMDb + `kmeans` OKLCH artwork pipeline, Letterboxd sync + live SSD `DirectoryWatcher`, and `keeno-brain` HTTP/SSE API server (`266/266` tests green)
- [x] **M3 · Native Player Spike** (`BEN-76`–`BEN-78`, [PR #4](https://github.com/0xqtpie/keeno/pull/4)) — `libmpv` `vo=gpu-next` + VideoToolbox Metal sublayer (`keeno_mpv_layer.m`), live zero-pause `Flat`/`Dialogue Boost`/`Night Mode` DSP, ASS subtitle scaling, frosted Metal OSD + corner Mini-Player (`0` idle `CADisplayLink` wakeups, `0` dropped 4K frames)
- [x] **M4 · Native Mac Cinema UI** (`BEN-79`–`BEN-82`, [PR #6](https://github.com/0xqtpie/keeno/pull/6)) — Editorial Nocturne Metal app (`pkg/mac/**`), dynamic Per-Film Color Worlds, true aspect-ratio Hero + edge-breaking native titles, Archival Dossier, Comfort Channels, Unified Library, First-Run Setup (`PATCH /profiles`), Fable 5.2 visual polish & 5 Retina Metal PNGs (`357/357` tests green)
- [x] **M5 · Mobile PWA & Match** (`BEN-83`–`BEN-85`, [PR #5](https://github.com/0xqtpie/keeno/pull/5)) — Embedded Editorial Nocturne `/remote` iPhone/iPad PWA, Throw-to-Screen live URL/M3U drawer, Tonight's Pick live WebSocket swipe Matchmaker, `ffmpeg -c:v copy` Watch Here HLS handoff + 3 Chrome viewport PNGs
- [x] **M6 · Hardening & Launch Prep** (`BEN-86`–`BEN-87`, [PR #7](https://github.com/0xqtpie/keeno/pull/7)) — End-to-end stream playback redemption (`GET /api/v1/streams/play/{token}`), speculative `< 1s` pre-warmer, rolling LaCie SSD LRU cache (`--cache-gb`), live phone-to-Mac SSE control (`toggle_pause`/`throw`/DSP), macOS `launchd` `KeepAlive` service (`0.03 s` recovery), public `README.md` + MIT `LICENSE`, and Sol 6.2 security & `ffmpeg` hardening (`399/399` tests green)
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
- `pkg/http` quirks: `pkg/http` emits its own plain-text 400/408/413/431 before handlers; `req.param(i)` is not percent-decoded (decode before validating); `WorkerHandler` is `shareable`, so services it uses (including `HttpsClient`) must be `shareable`; `BoundServer` and forked tasks are linear (consume on every error path).
- `libmpv 0.42` / macOS Metal quirks: `wid` still spawns a helper window, so `keeno_mpv_layer.m` hides it and reparents mpv's Metal view below `pkg/ui`'s transparent view; never enable window-level `GlassKnobs` over video; live-removing Night Mode `lavfi` filters freezes 4K for ~1s so `.Flat` bypasses live and clears on next seek/load; use `/opt/homebrew/include/mpv` (not `/opt/homebrew/include`) to preserve Blood's test cache; `on_input` with focus on the hidden player view catches any plain/Shift key without drawing a focus ring and preserves 0 idle `CADisplayLink` wakeups.
- `pkg/ui` alpha & preview quirks: `ui.Color` blends in linear light, so overlay scrims below `0.95` alpha let bright content bleed through — use `VEIL = 0.97` for sheets; `overlay: true` layers block page keys; use `snap_children: true` on stills to avoid `fade_exit` ghosts; `--preview-home --film <id>` renders any sample Color World (`itmfl`, `drive-my-car`, `2001`, `br2049`, `late-spring`, `le-samourai`).
- One title, one row (schema V3): the scanner names titles by file name (`film:heat:1995`), the catalog by IMDb id (`imdb:tt0113277`). `Store.merge_media` / `unite_media` join the two, and `media_aliases` / `episode_aliases` keep old ids working, so always go on with the `id` of the row that `get_media` / `get_episode` return. A build from before V3 refuses a database that this one has opened.
- `GET /api/v1/home` never waits for the internet: `run_catalog` asks Cinemeta and publishes `sync_complete`, on which `keeno.mac` loads Home again. Cinemeta artwork is fetched from an allowlist of hosts, checked at every redirect (`images.metahub.space` sends new titles to `live.metahub.space`).
- `design/` contains early HTML visual explorations (`visual-directions.html`, `visual-directions-v2.html`) and local poster assets; do not ship copyrighted film posters in public release builds.

## Next Step
1. **Live Household User Testing:** Run `./out/keeno-brain serve` + `./out/keeno-mac`, connect real AIOStreams / Torrentio TB / StremThru Torz / TorBox / Letterboxd / TMDb accounts in First-Run Setup (`⌘,`), test 4K HDR playback, `/remote` on iPhone, and Tonight's Pick swipe matching.
2. **Phase 2 (when ready):** `BEN-88` (AI Film Sommelier `⌘K` + opt-in YouTube module) & `BEN-89` (`keeno-tv` Android TV / Fire TV app sharing `keeno.core` `android-arm64`), plus Safari HEVC fMP4 Watch Here support.
