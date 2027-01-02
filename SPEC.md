# Keeno — Technical & Product Specification

> **A fast, art-directed, self-hosted 4K HDR home cinema written in Blood.**
> Built first as a rock-solid daily driver for a two-person Apple + Android TV household, and engineered from day one as a clean, zero-hardcoded-secrets open-source release.

---

## 1. Vision & Principles

Keeno replaces fragmented Stremio + Letterboxd + AirPlay setups with a single split-brain home cinema that feels **instant**, **quiet**, and **curated like a private screening room**.

### Core Design Pillars
1. **Felt speed beats benchmarks.** Instant playback (< 1s from Play to first video frame) via parallel addon racing, speculative stream pre-warming, pre-sized local artwork, and an optional rolling SSD cache on the host.
2. **Cinema-grade playback, zero browser compromises.** Native macOS Metal UI (`pkg/ui`) composited over a dedicated `libmpv` (`vo=gpu-next` + `libplacebo` + VideoToolbox) `CAMetalLayer` sublayer — true Apple XDR HDR headroom, Dolby Vision tone-mapping, crisp vector ASS subtitles, and zero idle wakeups once the OSD hides.
3. **Built for how people actually watch at home.** First-class **You · Partner · Together** profiles, **Letterboxd-native discovery & couch Matchmaker**, **Series Shuffle & Comfort Channels**, **Dialogue Boost / Night Mode** for real speakers, and **BYO-everything sources** (Stremio addons, TorBox, local SSD/NAS, M3U/live URL throw).
4. **Art-directed, never template slop.** Swiss editorial typography (`02 HU`) meets nocturnal dark-room cinema (`04 KEENO`), elevated by **Per-Film Color Worlds**, **true aspect-ratio frames with native-language title pairing**, and **SDR chrome / XDR film contrast**.
5. **Single-language Blood stack (`0.0.26`).** Pure, zero-GC native binaries with strict capability sandboxing (`caps`/`grants`), effect-based deterministic testing, and honest engineering around pre-alpha Blood caveats (OS-native TLS for secrets, explicit `fails` instead of traps, `launchd` supervision).

---

## 2. Target Hardware & Rollout Phases

### Household Environment (Reference Deployment)
- **Always-on Brain Host:** Mac mini (Apple Silicon) + 1 TB LaCie external SSD (future NAS-ready via mount/SMB).
- **Desktop Cinema:** MacBook Pro (XDR display) + Dell external SDR monitor + Edifier desk speakers.
- **Mobile & Tablet:** iPhone & iPad (Safari PWA / Web Cinema & Remote, zero App Store signing friction).
- **Living Room & Bedroom TVs (Phase 2):** Samsung TV (Google Play Store / Android TV) and Insignia TV (Fire OS / Android TV).

### Phased Delivery
- **Phase 1 (Daily Driver Desktop + Mobile + Brain):**
  - `keeno-brain` daemon on Mac mini (sources, metadata, Letterboxd, profiles, recommendations, Comfort Channels, speculative pre-warmer, SSD cache, HTTP/SSE/WS API).
  - `keeno-mac` native Metal app on macOS (`pkg/ui` + `libmpv` `gpu-next` sublayer, mini-player/PiP, audio DSP).
  - Embedded **Web/PWA Remote & Mobile Cinema** served directly by `keeno-brain` (iPhone/iPad remote control, Watch Here remux handoff, Tonight's Pick live swipe matchmaker, Throw-to-TV/Mac live stream URL).
- **Phase 1.5 (Fast Polish & Intelligence):**
  - **AI Film Sommelier** (`⌘K` conversational recommendation drawer wired to BYO LLM key or local Ollama, grounded in profile history + Letterboxd + live playable availability).
  - Optional **YouTube Watch Later / Subscriptions** opt-in source module (disabled by default so the cinema stays pure).
- **Phase 2 (Fast-Follow Living Room TV):**
  - `keeno-tv` for Android TV / Google TV / Fire TV sharing `keeno.core` compiled to `android-arm64` (`cdylib`) paired with hardware ExoPlayer/Media3 playback and D-pad-first Swiss cinema UI.

---

## 3. Visual System & Information Architecture

### 3.1 Aesthetic Direction: Editorial Nocturne
Synthesizes the blind-vote winners (**02 HU** + **04 KEENO**) with three signature "anti-boring" systems:

1. **Per-Film Color World (No Static Glare, No Generic Accent)**
   - When `keeno-brain` ingests a film/show's widescreen still and poster, it runs native Blood `pkg/image` + `pkg/color` + `pkg/kmeans` extraction in OKLCH space to derive a deterministic 4-token palette stored alongside metadata:
     - `ground`: deep nocturnal dark-room canvas (`OKLCH L 0.14–0.19`, subtle chroma `C <= 0.028` derived from the film's shadows, roughly `#0b0a0c`–`#19161b`).
     - `surface`: subtle architectural card/rail fill (`OKLCH L 0.19–0.24`).
     - `hairline`: crisp 1px structural divider (`OKLCH L 0.24–0.30`).
     - `ink_accent`: high-contrast editorial accent pulled from the film's signature hue (clamped to WCAG AA ≥ 4.5:1 against `ground`, e.g., *In the Mood for Love* oxblood/amber, *2001* pitch-black/HAL-red, *Drive My Car* Saab red/charcoal).
   - Transitions between films interpolate smoothly in sRGB/OKLCH (`pkg/motion` springs) when switching hero slides or opening a film dossier.

2. **True Aspect-Ratio Frames & Native-Language Title Pairing**
   - Hero frames physically reshape to the title's actual theatrical aspect ratio (`1.37:1`, `1.66:1`, `1.78:1`, `1.85:1`, `2.39:1`) instead of forcing arbitrary crops; the ratio is both experienced visually and annotated subtly in tabular metadata.
   - Monumental display typography breaks across the frame edge (`04 KEENO` collision), paired with the title's original-language script (e.g., vertical `花樣年華` beside *In the Mood for Love*, `ドライブ・マイ・カー` beside *Drive My Car*) when `original_title != title`.
   - On **Play**, the display title parts smoothly as the frame expands seamlessly into the `libmpv` playback surface.

3. **SDR Chrome / XDR Film Contrast**
   - All UI typography, Swiss grid hairlines, and glass controls render strictly in calm reference SDR (`<= 100 nits` equivalent on XDR displays).
   - Only the `libmpv` video layer (and optionally HDR-tagged hero stills) unlocks Apple XDR Extended Dynamic Range headroom, so cinema imagery physically glows out of an obsidian, glare-free room.

### 3.2 Typography & Grid Discipline
- **Grid:** Architectural Swiss baseline grid, hairline borders (`1px` physical / `0.5pt` Retina), sharp corners (`0–2px` on editorial frames, `8–12px` only on floating frosted OSD/mini-player). Zero drop-shadow mud or rounded-card bloat.
- **Type Hierarchy:**
  - **Display:** Tight-tracked editorial grotesque / neo-grotesque for monumental titles.
  - **UI Sans:** Crisp neutral sans for navigation, synopses, and profile pills.
  - **Tabular Mono:** Strictly for cinema craft & playback telemetry (`2.39:1` · `4K HDR10` · `2h 18m` · `ENDS 23:14` · `TORBOX CACHED`).

### 3.3 Information Architecture (Clean, Deliberate Navigation)
Replaces the noisy widget-collage mockups with four calm primary views plus global overlays:

- **Top Architectural Rail (48pt, auto-hiding in Player):**
  - Left: `keeno` lowercase wordmark + active Profile Switcher pill (`You` · `Partner` · `Together`).
  - Center: 4 destinations — **Home** · **Channels** · **Library** · **Match**.
  - Right: `⌘K` (Instant Search & AI Sommelier) · Live/Throw drawer trigger · Cast/Device target · Settings.
- **1. Home (Screening Room):**
  - **Full-bleed Cinema Hero:** One featured title at a time (true aspect ratio, edge-breaking title, instant `Play`, `Details`, `Next Pick`). Zero stacked dashboard widgets.
  - **Curated Shelves (profile-scoped):**
    1. *Continue Watching* (with exact time remaining & "Ends at HH:MM")
    2. *Watchlist Overlap* (when in `Together` — films on both Letterboxd watchlists; in solo profiles, *Your Watchlist · Now in 4K*)
    3. *Comfort Channels* (clean single-row tuner strip: one click jumps straight into a shuffled episode)
    4. *Because You Watched \<Title\>* (2–3 Netflix-style watch-history recommendation rows)
    5. *Recently Added / Local SSD*
- **2. Channels (Comfort Mode & Shuffle):**
  - One-tap **Shuffle Any Series** (*The Office*, *Star Trek: TNG*, etc.) with optional season toggles and smart anti-repeat memory.
  - **Custom Endless Channels** (e.g., *Background Sitcoms*, *Bedtime Trek*, *90s Sci-Fi*): weighted mix of shows, current "On Air" episode + "Up Next" pre-buffered episode, and instant **Pop to Mini-Player** (`P`) for desk background watching.
- **3. Library (Unified Sources):**
  - Unified filterable index across **Letterboxd Watchlists & Lists**, **TorBox Cloud**, **Local SSD / NAS**, and **Live / M3U**.
  - Film/Series **Dossier Sheet** (slides cleanly over dimmed canvas): director, cinematographer, year, aspect ratio, runtime + `ENDS AT`, Letterboxd community/partner ratings, selected best stream (`4K DV · TorBox · Instant` + manual stream picker drawer), subtitle/audio defaults, and `Cache to SSD` toggle.
- **4. Match ("Tonight's Pick"):**
  - Start a couch match session with optional filters (`Together Overlap`, `Under 2h`, `Mood/Genre`, `4K Cached Only`).
  - Displays a QR code / local link for phones; both partners swipe on iPhones via `/remote/match` (live WebSocket room); the first mutual Yes fires a celebratory match reveal with a one-tap **Play on Mac / TV**.
- **5. Player View (Pure Cinema):**
  - Full-window `libmpv` canvas (`vo=gpu-next`).
  - Minimal frosted Metal OSD appears only on mouse/keyboard activity and auto-hides after 2s (pausing `pkg/ui`'s `CADisplayLink` completely).
  - Controls: Play/Pause (`Space`), Scrub bar with chapter/intro markers, Audio track & **Audio Clarity preset** (`Flat` / `Dialogue Boost` / `Night Mode`), Subtitles (offset + size + ASS fidelity), Stream fallback switcher, Next/Shuffle (`N`), and **Mini-Player (`P`)** that shrinks the `CAMetalLayer` into a rounded corner window while browsing.

---

## 4. Feature Specification

### 4.1 Household Profiles (`You · Partner · Together`)
- Profiles are first-class rows in SQLite (`profiles` table) with distinct:
  - Watch history & resume positions (`watch_state`)
  - Letterboxd username / RSS / CSV link (`letterboxd_handle`)
  - Personal recommendation affinity graph
  - Active Comfort Channels & shuffle history
- **`Together` Profile:** Dedicated shared profile so couple shows never leak spoilers or pollute solo watch-history recommendations. Automatically computes **Watchlist Overlap** from linked individual profiles' Letterboxd watchlists.

### 4.2 Unified Source & Stream Resolution Engine
All sources normalize into a single `StreamCandidate` type ranked by hardware honesty and felt speed:
1. **Local SSD / NAS (`local`):** Direct file path or HTTP Range stream from `keeno-brain` (zero latency, highest priority when resolution matches).
2. **Rolling SSD Cache (`cached_local`):** Pre-fetched episodes/films stored on the LaCie SSD (configurable quota, e.g., 100 GB LRU).
3. **TorBox Native (`torbox`):** Direct API check for instant cached availability, cloud library items, and fast CDN download links.
4. **Stremio Addon Protocol (`stremio_addon`):** Standard `/manifest.json` + `/stream/{type}/{id}.json` support so users paste their exact **AIOStreams**, **Torrentio TB**, and **StremThru Torz** URLs with zero plugin rewrites.
5. **Live & Throw-to-Screen (`live`):**
   - BYO M3U/IPTV playlist parser + channel favorites.
   - **Throw URL:** Paste any HLS (`.m3u8`), DASH, or direct media URL from the laptop or phone PWA to launch immediately on `keeno-mac` (or Phase 2 TV) — replacing flaky AirPlay browser mirroring.
6. **Optional YouTube Module (Phase 1.5, opt-in):** Channel RSS + Watch Later shelf resolved via `yt-dlp` with SponsorBlock segment skipping into `libmpv` chapters.

### 4.3 Hardware-Honest Stream Ranker & Speculative Pre-Warmer
- **Client Capability Profile:** Each client reports display capabilities (SDR vs XDR/HDR10/DV, max resolution, audio channels & codec support). `keeno.core` filters/ranks candidates (preferring cached TorBox/local streams, avoiding unsupported Dolby Vision Profile 5 on SDR-only clients without tone-mapping, preferring 4K HDR10/DV on MacBook XDR, penalizing cams/broken codecs).
- **Parallel Racing:** Uses Blood's structured concurrency (`std.tasks`) + `pkg/cache` single-flight to query all enabled addons & TorBox in parallel with tight per-addon timeouts (e.g., 2.5s soft deadline, 6s hard cap), returning the winning cached candidate immediately while stragglers settle.
- **Speculative Pre-Warming:**
  - Hovering/focusing a Hero title or opening a Film Dossier triggers background stream resolution + HTTP `HEAD` / initial range warm-up (caching resolved stream URLs in memory with short TTL).
  - During Comfort Channel / Series playback, when `< 120s` remain in the current episode, `keeno-brain` resolves and pre-warms (or begins SSD-caching) the next queued/shuffled episode so auto-advance is near-instant.

### 4.4 Letterboxd-Native Discovery & Watch-History Recommendations
- **Letterboxd Sync (Zero Paid API Required):**
  - Periodic background sync (`pkg/schedule`) via public Letterboxd RSS feeds (`/rss/`), public watchlist pages/exports, and optional one-click Letterboxd ZIP/CSV import (for full historical ratings & diary).
  - Tracks **Watchlist**, **Diary / Watched**, **Star Ratings**, and **Selected Custom Lists** per profile.
  - **"Now in 4K" Radar:** Background job checks unwatched watchlist films against TMDb release status + addon/TorBox availability; flags newly available 4K/remux releases on Home.
- **Netflix-Style Watch-History Engine (Deterministic, Local, Fast):**
  - Runs locally inside `keeno-brain` using TMDb metadata (genres, directors, cast, keywords, decade, country, runtime, vote average, TMDb recommendations/similar) weighted by each profile's watch completions, rewatches, and Letterboxd ratings.
  - Generates 4–6 dynamic editorial shelves per profile with clear human explanations (*"Because You Watched Rome"*, *"Slow-Burn Neo-Noir"*, *"Under 100 Minutes"*, *"Acclaimed by Partner"*).
- **AI Film Sommelier Hook (Phase 1.5):**
  - `POST /api/v1/sommelier/chat` (SSE streaming) accepts natural-language prompts (*"just finished HBO Rome, what next?"*), injects a compact summary of the active profile's top-rated/recent titles + watchlist + current mood, calls a configured BYO LLM endpoint (via OS-native HTTPS), and resolves every recommended title into live playable Keeno cards with instant availability badges.

### 4.5 Series Shuffle & Comfort Channels
- **Smart Anti-Repeat Shuffle:** Tracks `channel_play_history` in SQLite; excludes recently played episodes (configurable window, default last 60% of series length or 30 days), supports season allowlists/blocklists (e.g., *The Office* S2–S7), and avoids consecutive episodes from the same show in multi-show channels.
- **Multi-Show Channels:** User-defined channels with show weights (e.g., *Bedtime Trek*: TNG 60%, DS9 40%; *Background Sitcoms*: The Office 50%, Seinfeld 50%) plus optional sleep timer (30m / 60m / end of episode) and automatic **Night Mode** audio toggle.

### 4.6 Audio Clarity DSP (For Real Speakers)
Built directly into `keeno.player` (`libmpv` audio filter graph `af`) and toggled live with zero playback interruption:
- **Flat (Reference):** Untouched stereo/surround downmix.
- **Dialogue Boost:** Subtle midrange vocal presence lift + light dynamic compression (`lavfi=[highpass=f=80,equalizer=f=2500:t=q:w=1.2:g=4,acompressor=threshold=-20dB:ratio=2.5:attack=15:release=150]`).
- **Night Mode:** Aggressive dynamic range compression + loudness normalization (`dynaudnorm` + gentle low-end roll-off) so whispers stay clear and explosions never rattle the room.

---

## 5. System Architecture (Full-Stack Blood `0.0.26`)

```text
┌────────────────────────────────────────────────────────────────────────────┐
│                         MAC MINI (Always-On Host)                          │
│  ┌──────────────────────────────────────────────────────────────────────┐  │
│  │                     keeno-brain (Blood 0.0.26)                       │  │
│  │  • HTTP/SSE/WS Server (pkg/http) + Embedded Web/PWA Remote           │  │
│  │  • SQLite WAL Store (pkg/bsqlite + pkg/sql.sqlite)                   │  │
│  │  • Addon Racer & Pre-Warmer (std.tasks + pkg/cache SingleFlight)     │  │
│  │  • Artwork Resizer & Per-Film OKLCH Color World (image/color/kmeans) │  │
│  │  • Local SSD/NAS Watcher (pkg/walk + pkg/watch) + Rolling Cache      │  │
│  │  • Letterboxd Sync, Matchmaker WS, Shuffle Engine, Recs Scorer       │  │
│  │  • OS-Native HTTPS Effect (keeno.net via pkg/objc NSURLSession)      │  │
│  └───────────────┬──────────────────────────────────┬───────────────────┘  │
│                  │ SQLite + Artwork + Cache         │ LAN / Tailscale      │
│                  ▼                                  │                      │
│         1 TB LaCie SSD (/Volumes/SharedStorage)     │                      │
└─────────────────────────────────────────────────────┼──────────────────────┘
                                                      │
         ┌────────────────────────────────────────────┼────────────────────┐
         ▼                                            ▼                    ▼
┌─────────────────────────────────┐  ┌──────────────────────────┐  ┌──────────────┐
│   keeno-mac (Native Blood App)  │  │  iPhone / iPad Web PWA   │  │   Phase 2:   │
│  • pkg/ui (Metal + Liquid Glass)│  │  • Served by keeno-brain │  │   keeno-tv   │
│  • libmpv vo=gpu-next sublayer  │  │  • Live Remote + Casting │  │  Android TV  │
│    (CAMetalLayer + VideoToolbox │  │  • Tonight's Pick Swipe  │  │  & Fire TV   │
│     + Apple XDR EDR + lavfi DSP)│  │  • Watch Here (remux)    │  │ (keeno.core  │
│  • 0 idle wakeups during video  │  │  • Throw Live URL        │  │  android-64) │
└─────────────────────────────────┘  └──────────────────────────┘  └──────────────┘
```

### 5.1 Blood Workspace Layout (`workspace.blood`)
Pinned to `toolchain: "0.0.26"` with explicit capability manifests (`caps` and `grants`) so pure business logic has zero host I/O access:

```text
keeno/
├── workspace.blood              # Toolchain pin ("0.0.26"), workspace members, FFI/cap grants
├── package.lock                 # Locked Blood first-party package versions
├── SPEC.md                      # This document
├── README.md                    # Public docs & quickstart
├── design/                      # Visual explorations & local test assets
├── pkg/
│   ├── core/                    # keeno.core — caps: [] (100% pure, deterministic)
│   │   ├── package.blood        # Models, StreamRanker, ShuffleEngine, RecsScorer, ColorWorld math
│   │   └── *_tests.blood        # Unit + pkg/verify property tests
│   ├── net/                     # keeno.net — swappable HttpsClient effect
│   │   ├── package.blood        # OS-native NSURLSession backend (pkg/objc) + FakeHttps for tests
│   │   └── adapters/            # Stremio Addon, TorBox, TMDb, Letterboxd, M3U parsers
│   ├── store/                   # keeno.store — pkg/bsqlite + WAL migrations & repositories
│   │   └── package.blood        # Profiles, Media, WatchState, Channels, Addons, CacheIndex
│   ├── brain/                   # keeno.brain — always-on daemon executable
│   │   ├── package.blood        # pkg/http router, SSE/WS hub, PreWarmer, Scanner, PaletteWorker
│   │   └── web/                 # Embedded minimal Web/PWA assets (Remote, Match, Mobile Watch)
│   ├── player/                  # keeno.player — libmpv C FFI + Obj-C CAMetalLayer host
│   │   ├── package.blood        # Ffi.macos linking libmpv + Metal/QuartzCore/Cocoa/CoreAudio
│   │   └── c/keeno_mpv_layer.m  # Minimal ~250 LOC Obj-C sublayer & libmpv event bridge
│   └── mac/                     # keeno.mac — native macOS Metal desktop app (pkg/ui + pkg/ui.app)
│       └── package.blood        # Swiss Editorial UI, XDR video compositing, Mini-Player, OSD
└── deploy/
    └── com.keeno.brain.plist    # macOS launchd KeepAlive template
```

### 5.2 Engineering Guardrails for Blood `0.0.26`
1. **No Unaudited TLS for Secrets:** Blood's `pkg/tls` / `pkg/http.tls` is explicitly pre-alpha and unaudited. All outbound HTTPS carrying API keys or addon URLs (TorBox, AIOStreams, TMDb, LLM providers) flows through `keeno.net.HttpsClient`, implemented on macOS via Apple's audited `NSURLSession` (`pkg/objc` / `Foundation.framework`). Remote off-LAN access to `keeno-brain` is terminated via Tailscale or Caddy (local LAN stays plaintext HTTP on `127.0.0.1` / LAN subnet).
2. **Trap-Free Handlers & Process Supervision:** Because runtime traps in Blood exit the process (`exit 101`), every HTTP route, parser, and worker returns explicit typed `fails { ... }` errors, uses `.get_view`/`.get_cloned` (never unchecked `[i]` indexing on untrusted data), and uses `std.SecureMap` for untrusted HTTP/JSON keys. `keeno-brain` ships with a `launchd` `KeepAlive` plist for millisecond auto-restart.
3. **Zero Hardcoded Secrets (Public Release Ready):** All credentials (TMDb key, TorBox API key, Stremio addon URLs, Letterboxd handles, optional LLM key) live in user data config (`~/.config/keeno/config.toml` or `$KEENO_DATA_DIR/keeno.db`, masked via `std.Redacted` in logs and errors) and are configured through a clean First-Run Setup screen.
4. **Embedded `libmpv` Layer Mechanics (`keeno.player`):**
   - `keeno_mpv_layer.m` inserts a dedicated `CAMetalLayer`-backed child `NSView` owned by `libmpv` (`vo=gpu-next`, `hwdec=videotoolbox`, `target-colorspace-hint=yes`) behind `pkg/ui`'s transparent Metal overlay view.
   - During playback, once OSD controls fade out, `pkg/ui` stops requesting frames (`0` idle `CADisplayLink` wakeups) while `libmpv` paces 23.976/24/60/120Hz video uninterrupted.
   - Mini-Player (`P`) animates the child video view's frame rect + rounded corner mask smoothly over the browsing UI without interrupting decode.
   - **Browser/iPhone "Watch Here" Handoff:** For iOS Safari (which cannot decode MKV/AC3 directly), `keeno-brain` spawns on-demand `ffmpeg -c:v copy` (zero video re-encoding, AAC stereo + optional Dialogue Boost audio remux) to fragmented HLS served over HTTP, keeping CPU near-zero on the Mac mini.

---

## 6. Data Model & API Contracts

### 6.1 Core SQLite Schema (`keeno.store`, WAL Mode)
- `profiles (id, name, kind ['solo'|'together'], letterboxd_handle, avatar_color, created_at)`
- `profile_members (together_profile_id, member_profile_id)`
- `sources (id, kind ['stremio_addon'|'torbox'|'local_dir'|'m3u'], name, config_json, enabled, priority, created_at)`
- `media_items (id, kind ['movie'|'series'], tmdb_id, imdb_id, title, original_title, year, runtime_min, aspect_ratio, director, cinematographer, overview, genres_json, poster_path, backdrop_path, palette_json, updated_at)`
- `episodes (id, series_id, season, episode, title, overview, runtime_min, still_path, air_date)`
- `local_files (id, source_id, path, size_bytes, mtime, media_id, episode_id, video_codec, hdr_format, audio_codec, width, height)`
- `watch_state (profile_id, media_id, episode_id, position_sec, duration_sec, completed, play_count, last_watched_at)`
- `letterboxd_entries (profile_id, media_id, in_watchlist, watched, rating_half_stars, lists_json, synced_at)`
- `channels (id, profile_id, name, shows_json, season_filters_json, audio_preset, sleep_min, created_at)`
- `channel_history (channel_id, episode_id, played_at)`
- `ssd_cache (id, stream_key, media_id, episode_id, file_path, size_bytes, pinned, last_accessed_at)`

### 6.2 Brain HTTP / SSE / WebSocket API (`/api/v1`)
- `GET /health` — status, version, uptime, active streams, SSD cache usage.
- `GET/POST/PATCH /profiles` — manage `You / Partner / Together` profiles.
- `GET /home?profile_id=...` — Hero picks (with `palette_json` & `aspect_ratio`) + ordered personalized shelves.
- `GET /media/{id}` — full Archival Dossier + seasons/episodes + local/Letterboxd status.
- `POST /streams/resolve` — parallel race across Local / Cache / TorBox / Stremio addons; accepts client capability profile; returns ranked `StreamCandidate[]`. `fast: true` answers 350 ms after the first good stream (4K at once); `fast: false` lists every source, and `patient: true` gives slow ones 8 s. A full list is kept for 15 minutes and answers both.
- `POST /streams/prewarm` — fire-and-forget speculative resolver & range pre-warmer. `full: true` also gets the whole list ready.
- `POST /watch/progress` — heartbeat watch position & completion (syncs live over SSE to all connected clients). `transient: true` is only passed on, and `paused` says whether the film stands still.
- `GET/POST /channels` & `POST /channels/{id}/next` — Comfort Channels CRUD + anti-repeat next episode + speculative prefetch trigger.
- `POST /sources` & `POST /sources/sync` — manage AIOStreams/Torrentio/TorBox/Local/M3U + trigger Letterboxd/Local scans.
- `POST /remote/throw` — throw a live HLS/stream URL or title directly to a connected `keeno-mac` (or Phase 2 TV) player. `volume_delta` turns the sound up or down from where it is, `volume` sets it.
- `GET /hls/{session_id}/index.m3u8` — on-demand `ffmpeg -c:v copy` remux stream for iPhone/iPad Watch Here.
- `GET /events` (SSE) — real-time watch progress, now-playing state, cache progress, and remote commands.
- `WS /match/{room_id}` — synchronized **Tonight's Pick** swipe session between two phones and the living-room/desktop screen.
- `POST /match/{room_id}/start` & `POST /match/{room_id}/cancel` — decide once whether the room's film starts (`now_playing`) or is called off (`match_cancelled`); asking again gives the same answer.
- `GET /art/{media_id}/{variant}` — pre-sized, locally cached WebP/JPEG artwork served straight from the LaCie SSD.
- `POST /sommelier/chat` *(Phase 1.5)* — SSE conversational recommendations grounded in profile history + availability.

---

## 7. Verification & Quality Bar

- **Pure Logic (`keeno.core`):** 100% deterministic `blood test` suite including `pkg/verify` property tests for:
  - Stream ranker invariants (local/cached preferred over uncached, SDR clients never pick un-tonemappable DV P5 over HDR10/SDR).
  - Comfort Channel anti-repeat shuffle (no repeats within window, respects season filters & multi-show weights).
  - Per-Film Color World WCAG contrast guarantee (`contrast(ink_accent, ground) >= 4.5`, `ground` luminance strictly dark-room safe).
- **Network & Storage (`keeno.net`, `keeno.store`):** Effect-faked `HttpsClient` tests (zero live internet required in CI) + `bsqlite` migration & WAL concurrency tests.
- **Native UI Visual Verification (`keeno.mac`):** Automated `--headless-render <png>` snapshots for Home, Film Dossier, Channels, and Player OSD (verifying typography, aspect-ratio framing, and Per-Film Color World palettes visually).
- **Playback Smoke Test (`keeno.player`):** Real 4K HDR / HEVC + ASS subtitle + live Dialogue Boost / Night Mode toggle smoke test on Apple Silicon macOS with `libmpv`, confirming `< 10%` CPU and clean `CADisplayLink` pause when OSD hides.
- **Finish Gate:** Every milestone must pass `blood check`, `blood test`, and `blood lint`.

---

## 8. Execution Roadmap (Phase 1)

| Milestone | Scope | Exit Criteria |
| :--- | :--- | :--- |
| **M0 · Workspace & Deps** | Initialize `workspace.blood` (`0.0.26`), `pkg/*` crates, install Homebrew `mpv` (`libmpv`), verify `blood check && blood test` across workspace. | Clean workspace build; `keeno-brain` & `keeno-mac` stub binaries compile and pass tests. |
| **M1 · Core Domain & Store** | `keeno.core` (models, ranker, anti-repeat shuffle, recs scorer, OKLCH color world) + `keeno.store` (`bsqlite` WAL schema & repos). | Full unit + `pkg/verify` property test suite green (`caps: []` on `core`). |
| **M2 · Brain & Sources** | `keeno.net` (`NSURLSession` HTTPS effect), Stremio Addon racer (AIOStreams/Torrentio/StremThru), TorBox client, TMDb metadata + artwork/palette pipeline, Local SSD scanner, Letterboxd RSS/CSV sync, HTTP/SSE server. | `keeno-brain` runs on Mac mini, indexes local SSD + Letterboxd + addons, resolves real TorBox streams in < 1.5s. |
| **M3 · Native Player Spike** | `keeno.player` (`libmpv` FFI + `keeno_mpv_layer.m` `CAMetalLayer` sublayer behind `pkg/ui`), VideoToolbox 4K HDR, XDR EDR, ASS subs, live Dialogue Boost / Night Mode, Mini-Player resize. | Standalone playback of 4K HDR stream inside Blood `pkg/ui` window with frosted Metal OSD & 0 idle wakeups. |
| **M4 · Native Mac Cinema UI** | `keeno.mac` implementing the Editorial Nocturne design system: Per-Film Color Worlds, true aspect-ratio Hero, `You/Partner/Together` switcher, Dossier sheet, Channels/Shuffle view, Library, First-Run Setup, keyboard shortcuts & Mini-Player. | Daily-driver usable on MacBook Pro + Dell monitor + Edifier speakers; headless PNGs visually verified. |
| **M5 · Mobile PWA & Match** | Embedded `/remote` PWA served by `keeno-brain`: iPhone/iPad remote control, **Tonight's Pick** live WebSocket swipe matchmaker, **Throw Live URL**, and `ffmpeg -c:v copy` **Watch Here** HLS handoff. | Two phones can swipe-match a film from `Together` watchlist overlap and launch playback on Mac in one tap. |
| **M6 · Hardening & Launch Prep** | Speculative pre-warming (< 1s start), LaCie SSD rolling cache, `launchd` service, public README/setup docs, secret-audit pass. | Running 24/7 on Mac mini as primary household driver; ready to share publicly on X. |
| **Phase 2 (Fast Follow)** | `keeno-tv` Android TV / Fire TV app sharing `keeno.core` (`android-arm64`) + Media3/ExoPlayer + TV D-pad UI for Samsung & Insignia TVs. | Full living-room + bedroom TV parity with `keeno-mac`. |
