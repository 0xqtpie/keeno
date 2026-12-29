# Keeno — Project Status

> Living handoff ledger. Update at the close of each milestone so any fresh thread starts at 100% velocity.

## Current State
- **Phase:** Starting **M0 · Workspace & Deps** (`milestone/m0-workspace`, `BEN-64`–`BEN-66`)
- **Repository:** `https://github.com/0xqtpie/keeno` (private during development)
- **Linear Board:** [Keeno (`P-BEN-9`)](https://linear.app/benbenben/project/keeno-2c9ef4952f36) — Team `BENBENBEN` (`BEN`), label `personal`, 26 cards (`BEN-64`–`BEN-89`)
- **Workspace Root:** `/Volumes/SharedStorage/Files/keeno`
- **Blood Toolchain:** `0.0.26` installed at `~/.blood/bin/blood` (`macos-arm64`), verified with native Metal `pkg/ui` `--headless-render`
- **Linear MCP:** Configured for `keeno` project (`https://mcp.linear.app/mcp`)

## Milestones
- [ ] **M0 · Workspace & Deps** (`BEN-64`–`BEN-66`) — `workspace.blood` (`0.0.26`), 6 `pkg/*` crates, `scripts/gate.sh`, Homebrew `mpv` (`libmpv`)
- [ ] **M1 · Core Domain & Store** (`BEN-67`–`BEN-70`) — `keeno.core` (`caps: []` + `pkg/verify` tests) + `keeno.store` (`bsqlite` WAL)
- [ ] **M2 · Brain & Sources** (`BEN-71`–`BEN-75`) — `keeno.net` (`NSURLSession`), Stremio addons, TorBox, TMDb, Letterboxd, SSD scanner, HTTP/SSE server
- [ ] **M3 · Native Player Spike** (`BEN-76`–`BEN-78`) — `keeno.player` (`libmpv` `vo=gpu-next` + `keeno_mpv_layer.m` `CAMetalLayer` sublayer, XDR EDR, DSP)
- [ ] **M4 · Native Mac Cinema UI** (`BEN-79`–`BEN-82`) — `keeno.mac` Editorial Nocturne Metal app + headless PNG visual gate
- [ ] **M5 · Mobile PWA & Match** (`BEN-83`–`BEN-85`) — Embedded `/remote` PWA, Tonight's Pick WS matchmaker, Throw Live URL, `ffmpeg -c:v copy` Watch Here
- [ ] **M6 · Hardening & Launch Prep** (`BEN-86`–`BEN-87`) — Speculative pre-warmer, rolling LaCie SSD cache, `launchd`, public docs & secret audit
- [ ] **Phase 2 · TV & Sommelier** (`BEN-88`–`BEN-89`) — AI Film Sommelier, optional YouTube module, `keeno-tv` Android TV / Fire TV

## Host Environment Notes (Mac mini Apple Silicon)
- Installed: `blood 0.0.26`, `ffmpeg`, `yt-dlp`, `sqlite`, `gh` (`0xqtpie`, SSH).
- Pending install (M0): `brew install mpv` (for `libmpv` headers & dylib in `/opt/homebrew/{include,lib}`).
- Blood local docs for agents: `~/.blood/default/share/skill/SKILL.md` and `blood guide <topic>`.

## Known Quirks & Decisions
- `pkg/tls` / `pkg/http.tls` in Blood `0.0.26` are unaudited pre-alpha → all outbound authenticated HTTPS goes through `keeno.net.HttpsClient` (`NSURLSession` via `pkg/objc`).
- Runtime traps in Blood exit `101` → enforce `fails { ... }`, `.get_view`/`.get_cloned`, `std.SecureMap`, and `launchd` `KeepAlive`.
- `design/` contains early HTML visual explorations (`visual-directions.html`, `visual-directions-v2.html`) and local poster assets; do not ship copyrighted film posters in public release builds.

## Next Step
1. Complete **M0** (`BEN-64`, `BEN-65`, `BEN-66`) on branch `milestone/m0-workspace`, open PR with gate output & headless Metal PNG, run Astra 6.3 review loop, merge to `main`.
2. Immediately fan out **M1** (`BEN-67`, `BEN-68`, `BEN-69`, `BEN-70`) in parallel worktrees once M0 merges.
