# Keeno — Project Status

> Living handoff ledger. Update at the close of each milestone so any fresh thread starts at 100% velocity.

## Current State
- **Phase:** Pre-M0 (Planning & Software Factory complete; ready to seed Linear board and start **M0 · Workspace & Deps**)
- **Repository:** `https://github.com/0xqtpie/keeno` (private during development)
- **Workspace Root:** `/Volumes/SharedStorage/Files/keeno`
- **Blood Toolchain:** `0.0.26` installed at `~/.blood/bin/blood` (`macos-arm64`), verified with native Metal `pkg/ui` `--headless-render`
- **Linear MCP:** Configured for `keeno` project (`https://mcp.linear.app/mcp`)

## Milestones
- [ ] **M0 · Workspace & Deps** — `workspace.blood` (`0.0.26`), 6 `pkg/*` crates, `scripts/gate.sh`, Homebrew `mpv` (`libmpv`)
- [ ] **M1 · Core Domain & Store** — `keeno.core` (`caps: []` + `pkg/verify` tests) + `keeno.store` (`bsqlite` WAL)
- [ ] **M2 · Brain & Sources** — `keeno.net` (`NSURLSession`), Stremio addons, TorBox, TMDb, Letterboxd, SSD scanner, HTTP/SSE server
- [ ] **M3 · Native Player Spike** — `keeno.player` (`libmpv` `vo=gpu-next` + `keeno_mpv_layer.m` `CAMetalLayer` sublayer, XDR EDR, DSP)
- [ ] **M4 · Native Mac Cinema UI** — `keeno.mac` Editorial Nocturne Metal app + headless PNG visual gate
- [ ] **M5 · Mobile PWA & Match** — Embedded `/remote` PWA, Tonight's Pick WS matchmaker, Throw Live URL, `ffmpeg -c:v copy` Watch Here
- [ ] **M6 · Hardening & Launch Prep** — Speculative pre-warmer, rolling LaCie SSD cache, `launchd`, public docs & secret audit

## Host Environment Notes (Mac mini Apple Silicon)
- Installed: `blood 0.0.26`, `ffmpeg`, `yt-dlp`, `sqlite`, `gh` (`0xqtpie`, SSH).
- Pending install (M0): `brew install mpv` (for `libmpv` headers & dylib in `/opt/homebrew/{include,lib}`).
- Blood local docs for agents: `~/.blood/default/share/skill/SKILL.md` and `blood guide <topic>`.

## Known Quirks & Decisions
- `pkg/tls` / `pkg/http.tls` in Blood `0.0.26` are unaudited pre-alpha → all outbound authenticated HTTPS goes through `keeno.net.HttpsClient` (`NSURLSession` via `pkg/objc`).
- Runtime traps in Blood exit `101` → enforce `fails { ... }`, `.get_view`/`.get_cloned`, `std.SecureMap`, and `launchd` `KeepAlive`.
- `design/` contains early HTML visual explorations (`visual-directions.html`, `visual-directions-v2.html`) and local poster assets; do not ship copyrighted film posters in public release builds.

## Next Step
1. Commit `SPEC.md`, `AGENTS.md`, `STATUS.md`, and `.gitignore` to `main` and push to `origin`.
2. In a fresh thread (or immediately once Linear MCP loads), create the **Keeno** Linear project + **M0–M6** issues and open `milestone/m0-workspace`.
