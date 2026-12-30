# Keeno

**A fast, art-directed, self-hosted 4K HDR home cinema for the Mac.**

Keeno is a native Metal app, a small always-on server and a phone remote, made for two people deciding what to watch tonight. It is written in [Blood](https://github.com/anomalyco/blood) `0.0.26` and plays films through `libmpv`'s `gpu-next` renderer. You bring the sources: your own files, TorBox, Stremio addons, live playlists.

There is no account and no telemetry. Your library, history and keys stay on your Mac.

> [!NOTE]
> **Status: Phase 1 complete (macOS Apple Silicon + iPhone/iPad `/remote` PWA).** Native Metal UI, `libmpv` `gpu-next` 4K playback, Stremio addon / TorBox / local SSD playback, speculative pre-warming, rolling SSD cache, live `/remote` control & Tonight's Pick swipe Matchmaker are all wired end-to-end. Android TV / Fire TV (`keeno-tv`) and the AI Film Sommelier are planned for Phase 2.

## What it does

**Editorial Nocturne.** A Swiss grid in a dark room.
- *Per-Film Color Worlds:* each film's background, lines and accent are derived from its own artwork in OKLCH, always dark, and always readable (WCAG AA).
- *True aspect ratios:* a 1.37:1 film gets a 1.37:1 frame, and a 2.39:1 film a wide one.
- *Native titles:* 花樣年華 stands beside *In the Mood for Love*.
- *SDR chrome, XDR film:* the interface stays dim, and only the picture uses your display's HDR headroom.

**You · Partner · Together.** Three profiles, each with its own history and recommendations. What you watch together stays out of your solo picks.

**Watchlist Overlap and Tonight's Pick.** Keeno reads both public Letterboxd watchlists and shows the films you both want. Can't decide? Each of you swipes on your own phone, and the first film you both say yes to wins.

**Series Shuffle and Comfort Channels.** Shuffle any series, or mix several into a channel that always has something on. You choose the seasons, and Keeno holds back episodes from the last 30 days for as long as there are others left.

**Audio Clarity.** *Dialogue Boost* lifts voices, and *Night Mode* evens out whispers and explosions. Press `A` to switch while the film plays.

**A remote in every pocket.** `/remote` is a web app for iPhone and iPad, served by Keeno itself, with nothing to install from a store. Use it as a remote, throw a stream's address to the big screen, or watch on the phone: `ffmpeg` repackages the film for Safari without re-encoding the picture.

**Quiet while it plays.** Two seconds after you let go of the mouse the controls fade, and the interface stops drawing: 0 idle `CADisplayLink` wakeups while `libmpv` plays 4K on its own.

## Quickstart

You need a Mac with Apple Silicon, macOS 15 or later, [Homebrew](https://brew.sh), and Xcode's command line tools (`xcode-select --install`).

### 1. Install the tools

```sh
brew install mpv ffmpeg
```

Then Blood. Read the installer before you run it:

```sh
curl -fsSLO https://raw.githubusercontent.com/anomalyco/blood/HEAD/tools/install/install.sh
less install.sh
sh install.sh
export PATH="$HOME/.blood/bin:$PATH"
blood toolchain install 0.0.26
```

Keeno is pinned to Blood `0.0.26`, so a newer default does no harm.

### 2. Build

```sh
git clone https://github.com/0xqtpie/keeno.git
cd keeno
blood build keeno.brain.main -o ./keeno-brain
blood build keeno.mac.main -o ./keeno-mac
```

A linker warning that `libmpv` "was built for newer version" is harmless.

Curious first? `./keeno-mac --preview-home` opens a sample library that needs no server.

### 3. Start the brain

`keeno-brain` keeps the library and talks to your sources. Give it a free [TMDb](https://www.themoviedb.org/settings/api) *API Read Access Token*, the long one. Posters, film details and most addon lookups depend on it. This way it stays out of your shell history:

```sh
read -rs TMDB_BEARER_TOKEN && export TMDB_BEARER_TOKEN   # paste, then press Return
./keeno-brain serve
```

It answers on `http://127.0.0.1:7878` and keeps its data in `~/Library/Application Support/Keeno`. Use `--port` and `--data-dir` to change either.

### 4. Open the cinema

In another terminal, on the same Mac:

```sh
./keeno-mac
```

Press `⌘,` for **Setup** and fill in what you have:

| Field | What goes in |
| :--- | :--- |
| You, Partner | Two names, and your Letterboxd usernames. The profiles and watchlists have to be public. |
| Stremio addon | The `manifest.json` address from your addon's own configure page: **AIOStreams**, **Torrentio TB**, **StremThru Torz** or any other. |
| TorBox key | The API key from your TorBox settings. |
| Films on this Mac | A folder, such as `/Volumes/Films`. Keeno follows changes to it. |

Saving starts the first sync. New files are noticed on their own, but Letterboxd, posters and film details are only fetched during a sync, 200 titles at a time. Run another whenever you like:

```sh
curl -X POST http://127.0.0.1:7878/api/v1/sources/sync
```

Setup holds one addon. AIOStreams can combine several behind one address, or you can add more yourself:

```sh
read -rs ADDON   # paste the manifest address, then press Return
printf '{"kind":"stremio_addon","name":"Torrentio TB","config":{"manifest_url":"%s"}}' "$ADDON" |
  curl -H 'Content-Type: application/json' --data-binary @- http://127.0.0.1:7878/api/v1/sources
```

Live channels work the same way, with `"kind":"m3u"` and `"config":{"url":"…"}`.

### 5. Keep it running

Stop the `keeno-brain` from step 3, then install it as a `launchd` agent. It starts at login and comes back if it ever crashes:

```sh
./deploy/install-launchd.sh --dry-run   # shows what it would install
./deploy/install-launchd.sh
```

The installer asks for the paths and the TMDb token, writes `~/Library/LaunchAgents/com.keeno.brain.plist` readable only by you, and prints the commands that load it:

```sh
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.keeno.brain.plist   # start
launchctl bootout gui/$(id -u)/com.keeno.brain                                  # stop
```

Logs are in `~/Library/Logs/keeno-brain.out.log` and `keeno-brain.err.log`. If your films are on an external drive, macOS may ask once whether `keeno-brain` may read it.

### 6. Open the remote on your phone

By default only the Mac itself can reach `keeno-brain`. The safe way to let phones in is [Tailscale](https://tailscale.com), which adds encryption and admits only your own devices:

```sh
tailscale serve --bg 7878
```

Open `https://<your-mac>.<your-tailnet>.ts.net/remote` in Safari, then Share → **Add to Home Screen**. To have Tonight's Pick show a link that phones can open, start the Mac app with the same address:

```sh
./keeno-mac --brain https://<your-mac>.<your-tailnet>.ts.net
```

For now the phone can only control a Mac app that reaches the brain over `http://` (this Mac, a LAN or a Tailscale IP): with an `https://` address `keeno-mac` gets no live events.

`KEENO_BRAIN_URL` does the same as `--brain`. It's also how you run `keeno-mac` on a different Mac from `keeno-brain`.

The first time, a Mac or phone that comes in over the LAN shows six digits and waits. Approve them in Keeno on the host Mac, on a phone that is paired already, or in a terminal on the host:

```sh
./keeno-brain pair approve 482913
```

`keeno-mac` keeps the key it gets in `~/Library/Application Support/Keeno/device_tokens.json`, or in the file that `KEENO_TOKEN_FILE` names.

Without Tailscale, on a home network you trust, pass `--host 0.0.0.0` to `keeno-brain serve` or to the installer and open `http://<your-mac's-address>:7878/remote`. Read [Security and privacy](#security-and-privacy) first.

## Keys

| Browsing | | Playing | |
| :--- | :--- | :--- | :--- |
| `Space` | Play | `Space` | Play or pause |
| `D` | Dossier | `←` `→` | Skip 10 seconds |
| `N` | Next film, or shuffle the channel | `A` | Flat, Dialogue Boost, Night Mode |
| `1` `2` `3` | You, Partner, Together | `S` | Subtitles: off, normal, larger |
| `⌘1` to `⌘4` | Home, Channels, Library, Match | `P` | Mini-Player |
| `⌘K` · `⌘,` | Search · Setup | `Esc` | Back to browsing |

To play one file without a server: `./keeno-mac --play film.mkv`.

## How it fits together

```text
┌───────────────────────────────────────────────────────────────┐
│  keeno-brain  ·  always on, on your Mac                       │
│                                                               │
│  HTTP, live events and WebSocket API   +   /remote web app    │
│  Library, history, channels (SQLite)   +   folder watcher     │
│  Addon and TorBox racer                +   Letterboxd sync    │
│  Artwork and Per-Film Color Worlds     +   ffmpeg for phones  │
│  Outbound HTTPS through NSURLSession                          │
└──────────────┬────────────────────────────────┬───────────────┘
               │ this Mac, or HTTPS             │ Tailscale or LAN
               ▼                                ▼
┌──────────────────────────────┐  ┌─────────────────────────────┐
│  keeno-mac                   │  │  iPhone and iPad            │
│  Metal interface (pkg/ui)    │  │  Remote · Tonight's Pick    │
│  over libmpv vo=gpu-next     │  │  Throw a stream             │
│  VideoToolbox · HDR · DSP    │  │  Watch Here                 │
└──────────────────────────────┘  └─────────────────────────────┘
```

| Package | What it holds |
| :--- | :--- |
| `pkg/core` | Stream ranking, shuffle, recommendations, color. Pure: it has no access to files, network or clock. |
| `pkg/net` | HTTPS, and the Stremio, TorBox, TMDb and Letterboxd clients. |
| `pkg/store` | The SQLite library. |
| `pkg/brain` | The server and the phone app. |
| `pkg/player` | `libmpv` and its Metal layer. |
| `pkg/mac` | The Mac app. |

**Why `NSURLSession`?** Blood ships its own TLS, but it is young and unaudited. Addon addresses and API keys are secrets, so Keeno sends them only through the TLS that Apple maintains. The [finish gate](scripts/gate.sh) fails if anyone reaches for `pkg/tls`.

[SPEC.md](SPEC.md) has the full design.

## Security and privacy

- **Other devices are paired, not signed in.** `keeno-brain` listens on `127.0.0.1` unless you say otherwise. With `--host`, it asks every device but the Mac it runs on for a key, which the device gets once you approve its code. A proxy on that Mac, such as `tailscale serve` or Caddy, counts as the Mac itself: whoever gets through the proxy can use Keeno and change its settings. Keys and films cross a LAN unencrypted. **Never expose its plain HTTP to the internet**, and don't forward its port. Use Tailscale, or Caddy on the same Mac (`reverse_proxy 127.0.0.1:7878`), reachable only from your LAN or VPN.
- **Keys stay on your Mac.** They are stored in `keeno.db`, which only your user can read (`0600`). It isn't encrypted, so treat backups of it as secret. The API never returns a key or addon address, and the Mac app keeps no copy. To play a remote stream, `GET /api/v1/streams/play/{token}` redirects the player straight to the link the addon or TorBox gave for that film, usually on a CDN. Addon manifest addresses and TorBox keys stay with `keeno-brain`. Setup refuses to send keys over plain HTTP to another machine.
- **The TMDb token** comes from the environment. The `launchd` installer stores it in the installed agent (`0600`), never in this repository.
- **What leaves your Mac:** requests to TMDb, Letterboxd, TorBox and the addons and playlists you add. Nothing else.

Found a hole? Please report it through GitHub's private vulnerability reporting, not in a public issue.

## Development

```sh
blood test                       # fast, run it often
./scripts/gate.sh                # everything: check, test, lint, safety and secret scan
./scripts/gate.sh --static-only  # only the safety and secret scan, no toolchain needed
```

Every screen opens with a sample library, without a server:

```sh
./keeno-mac --preview-home --film drive-my-car   # or itmfl, 2001, br2049, late-spring, le-samourai
./keeno-mac --preview-dossier
./keeno-mac --preview-channels
./keeno-mac --preview-osd
./keeno-mac --preview-miniplayer
```

`--preview-library`, `--preview-match`, `--preview-search`, `--preview-setup` and `--preview-pair` work too. To render one to a file, for a pull request:

```sh
./keeno-mac --preview-home --headless-render home.png --frames 3
```

Read [AGENTS.md](AGENTS.md) before you send a change. It covers Blood's sharp edges, the design rules and how reviews work.

## License

[MIT](LICENSE). Keeno comes with no films, addons or accounts. What you connect to it, and whether you may, is up to you.

Film details and artwork come from TMDb. This product uses the TMDB API but is not endorsed or certified by TMDB. Keeno isn't affiliated with Letterboxd, TorBox or Stremio.
