#!/usr/bin/env bash
#
# Installs keeno-brain as a launchd agent: started at login, restarted if it stops.
# Writes ~/Library/LaunchAgents/com.keeno.brain.plist and prints the launchctl commands
# that load and unload it. It never runs them itself.
# Works with macOS's stock bash 3.2 and BSD userland.

set -euo pipefail
export LC_ALL=C

label=com.keeno.brain

usage() {
  cat <<'USAGE'
usage: deploy/install-launchd.sh [options]

  --bin PATH       the keeno-brain binary (default: ./keeno-brain in this repository, then $PATH)
  --data-dir DIR   library, artwork and cache (default: $KEENO_DATA_DIR, then
                   ~/Library/Application Support/Keeno)
  --host ADDR      IPv4 address to listen on (default: 127.0.0.1)
  --port PORT      port to listen on (default: 7878)
  --cache-gb N     size of the SSD cache in GB (default: 100)
  --yes            ask nothing: take the defaults, replace an installed agent
  --dry-run        print the agent that would be installed, and change nothing
  -h, --help       show this help

Set TMDB_BEARER_TOKEN in the environment to store a TMDb read access token in the agent, which
only you can read. Without it, the token of an agent installed earlier is kept.

The agent also tells keeno-brain which commit it was built from: $KEENO_BUILD_COMMIT, or else that of
the Keeno.app it is in, or the one checked out here for a keeno-brain in this repository.
USAGE
}

die() { printf 'install-launchd: %s\n' "$1" >&2; exit 1; }
die_usage() { printf 'install-launchd: %s\n\n' "$1" >&2; usage >&2; exit 2; }

repo=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
template="$repo/deploy/$label.plist"

bin="" data_dir="" host=127.0.0.1 port=7878 cache_gb=100 yes=0 dry_run=0
while [ $# -gt 0 ]; do
  case "$1" in
    --bin | --data-dir | --host | --port | --cache-gb)
      if [ $# -lt 2 ] || [ -z "$2" ]; then die_usage "$1 needs a value"; fi
      case "$1" in
        --bin) bin=$2 ;;
        --data-dir) data_dir=$2 ;;
        --host) host=$2 ;;
        --port) port=$2 ;;
        --cache-gb) cache_gb=$2 ;;
      esac
      shift
      ;;
    --yes) yes=1 ;;
    --dry-run) dry_run=1 ;;
    -h | --help) usage; exit 0 ;;
    *) die_usage "unknown argument: $1" ;;
  esac
  shift
done

[ "$(uname -s)" = Darwin ] || die "launchd is part of macOS, and this is not a Mac"
[ "$(id -u)" != 0 ] || die "run this as yourself, without sudo: the agent belongs to your login"
[ -n "${HOME:-}" ] || die "\$HOME is not set"
[ -f "$template" ] || die "the template is missing: $template"

agents="$HOME/Library/LaunchAgents"
target="$agents/$label.plist"

# ------------------------------------------------------------------ settings

interactive=0
if [ "$yes" = 0 ] && [ "$dry_run" = 0 ] && [ -t 0 ] && [ -t 1 ]; then interactive=1; fi

# ask PROMPT DEFAULT: prints the answer, or DEFAULT for an empty one.
ask() {
  local answer
  read -r -p "$1 [$2]: " answer || die "cancelled"
  # A typed ~ is not expanded by the shell.
  # shellcheck disable=SC2088
  case "$answer" in "~/"*) answer="$HOME/${answer#??}" ;; esac
  printf '%s' "${answer:-$2}"
}

# is_ipv4 ADDR: four numbers from 0 to 255, without leading zeros, which some programs read as octal.
is_ipv4() {
  local octet='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
  [[ $1 =~ ^$octet\.$octet\.$octet\.$octet$ ]]
}

absolute() { case "$1" in /*) printf '%s' "$1" ;; *) printf '%s' "$PWD/${1#./}" ;; esac; }

if [ -z "$bin" ]; then
  if [ -x "$repo/keeno-brain" ]; then bin="$repo/keeno-brain"
  else bin=$(command -v keeno-brain || true); fi
  if [ "$interactive" = 1 ]; then bin=$(ask "keeno-brain binary" "${bin:-$repo/keeno-brain}"); fi
fi
if [ -z "$data_dir" ]; then
  data_dir=${KEENO_DATA_DIR:-"$HOME/Library/Application Support/Keeno"}
  if [ "$interactive" = 1 ]; then data_dir=$(ask "Data folder" "$data_dir"); fi
fi

notes=()
found=1
if [ -z "$bin" ] || [ ! -f "$bin" ] || [ ! -x "$bin" ]; then
  build="blood build keeno.brain.main -o ./keeno-brain"
  [ "$dry_run" = 1 ] || die "no keeno-brain at ${bin:-$repo/keeno-brain}. Build it with: $build"
  found=0
  bin=${bin:-"$repo/keeno-brain"}
  notes+=("No keeno-brain there yet. Before installing: $build")
fi
bin=$(absolute "$bin")
data_dir=$(absolute "$data_dir")

case "$bin$data_dir$HOME" in *[[:cntrl:]]*) die "paths can't contain control characters" ;; esac
case "$port" in *[!0-9]* | ??????*) die_usage "--port should be a number from 1 to 65535" ;; esac
if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then die_usage "--port should be a number from 1 to 65535"; fi
case "$cache_gb" in *[!0-9]* | ???????*) die_usage "--cache-gb should be a whole number" ;; esac
if [ "$host" != localhost ] && ! is_ipv4 "$host"; then
  die_usage "--host should be localhost or an IPv4 address, four numbers from 0 to 255, but it is: $host"
fi
case "$host" in
  127.0.0.1 | localhost) ;;
  *) notes+=("There is no sign-in: anyone who can reach $host:$port is in charge. Trusted networks only.") ;;
esac

# keeno-brain exits at once on a flag it doesn't know, and launchd would start it again forever.
use_cache=1
if [ "$found" = 1 ]; then
  help=$("$bin" --help 2>&1) || die "$bin --help failed, so this is not a working keeno-brain"
  case "$help" in *--data-dir*) ;; *) die "$bin is not keeno-brain" ;; esac
  case "$help" in
    *--cache-gb*) ;;
    *) use_cache=0; notes+=("This keeno-brain has no --cache-gb, so it was left out. Run this again after an update.") ;;
  esac
fi

# Only for show in /api/v1/health, so nothing fails without it.
commit=${KEENO_BUILD_COMMIT:-}
if [ -z "$commit" ]; then
  real=$(realpath "$bin" 2>/dev/null) || real=$bin
  case "$real" in
    */Contents/Helpers/keeno-brain)
      commit=$(plutil -extract KeenoBuildCommit raw -o - "${real%/Helpers/keeno-brain}/Info.plist" 2>/dev/null) || commit=""
      ;;
    "$repo"/*)
      if [ "$(git -C "$repo" rev-parse --show-toplevel 2>/dev/null)" = "$repo" ]; then
        commit=$(git -C "$repo" rev-parse --short HEAD 2>/dev/null) || commit=""
      fi
      ;;
  esac
fi
case "$commit" in "" | *[!A-Za-z0-9._-]*) commit=unknown ;; esac

token=${TMDB_BEARER_TOKEN:-}
if [ -z "$token" ] && [ -f "$target" ]; then
  token=$(plutil -extract EnvironmentVariables.TMDB_BEARER_TOKEN raw -o - "$target" 2>/dev/null) || token=""
fi
if [ -z "$token" ] && [ "$interactive" = 1 ]; then
  read -r -s -p "TMDb read access token, for posters (hidden, Enter to skip): " token || die "cancelled"
  echo
fi
case "$token" in *[[:cntrl:][:space:]]*) die "the TMDb token contains spaces or control characters" ;; esac
[ -n "$token" ] || notes+=("No TMDb token: films will have no posters or details. Set TMDB_BEARER_TOKEN and run this again.")
if [ "$dry_run" = 1 ] && [ -n "$token" ]; then token="(hidden)"; fi

# -------------------------------------------------------------------- render

# Values go through the environment, because a process's arguments are visible to every user.
render() {
  R_BIN=$bin R_DATA=$data_dir R_HOME=$HOME R_HOST=$host R_PORT=$port R_CACHE=$cache_gb \
    R_USE_CACHE=$use_cache R_COMMIT=$commit R_TOKEN=$token awk '
    function xml(s) { gsub(/&/, "\\&amp;", s); gsub(/</, "\\&lt;", s); gsub(/>/, "\\&gt;", s); return s }
    function fill(line, name, value,   at) {
      at = index(line, name)
      return at ? substr(line, 1, at - 1) xml(value) substr(line, at + length(name)) : line
    }
    # Comments are for readers of the template.
    /^[ \t]*<!-- __KEENO_ENVIRONMENT__ -->$/ {
      print "    <key>EnvironmentVariables</key>\n    <dict>\n        <key>KEENO_BUILD_COMMIT</key>"
      print "        <string>" xml(ENVIRON["R_COMMIT"]) "</string>"
      if (ENVIRON["R_TOKEN"] != "") {
        print "        <key>TMDB_BEARER_TOKEN</key>\n        <string>" xml(ENVIRON["R_TOKEN"]) "</string>"
      }
      print "    </dict>"
      next
    }
    /<!--/ { comment = 1 }
    comment { if (/-->/) comment = 0; next }
    /^[ \t]*$/ { next }
    flag != "" {
      value = ENVIRON[flag]; flag = ""
      if (value != "") sub(/>[^<]*</, ">" value "<")
      if (skip) { skip = 0; next }
    }
    /<string>--host</ { flag = "R_HOST" }
    /<string>--port</ { flag = "R_PORT" }
    /<string>--cache-gb</ { flag = "R_CACHE"; if (ENVIRON["R_USE_CACHE"] == "0") { skip = 1; next } }
    {
      $0 = fill($0, "__KEENO_BRAIN_BIN__", ENVIRON["R_BIN"])
      $0 = fill($0, "__KEENO_DATA_DIR__", ENVIRON["R_DATA"])
      print fill($0, "__HOME__", ENVIRON["R_HOME"])
    }
  ' "$template"
}

agent=$(render)
printf '%s\n' "$agent" | plutil -lint -s - || die "the agent came out malformed, nothing was installed"

print_notes() {
  local note
  # bash 3.2 calls an empty array unset.
  for note in ${notes[@]+"${notes[@]}"}; do printf 'note: %s\n' "$note"; done
}

print_commands() {
  cat <<COMMANDS

Start it now, and at every login:
  launchctl bootstrap gui/$(id -u) "$target"

Stop it, and don't start it at login. Do this before loading a changed agent:
  launchctl bootout gui/$(id -u)/$label

Restart it, after building a new keeno-brain. Its health page names the old commit until you run
this installer again:
  launchctl kickstart -k gui/$(id -u)/$label

Check on it:
  launchctl print gui/$(id -u)/$label
  curl http://$([ "$host" = 0.0.0.0 ] && echo 127.0.0.1 || echo "$host"):$port/api/v1/health
  tail -f "$HOME/Library/Logs/keeno-brain.err.log"
COMMANDS
}

if [ "$dry_run" = 1 ]; then
  printf 'Dry run: nothing was changed. This would become %s (mode 0600):\n\n%s\n\nplutil -lint: OK\n' "$target" "$agent"
  print_notes
  print_commands
  exit 0
fi

# ------------------------------------------------------------------- install

if [ "$interactive" = 1 ]; then
  verb=Install
  [ ! -e "$target" ] || verb=Replace
  read -r -p "$verb $target? [y/N]: " answer || die "cancelled"
  case "$answer" in y | Y | yes) ;; *) die "cancelled, nothing was changed" ;; esac
elif [ -e "$target" ] && [ "$yes" = 0 ]; then
  die "$target exists. Pass --yes to replace it"
fi

mkdir -p -- "$agents" "$HOME/Library/Logs"
# Written beside the target and moved over it, so it is never half there or readable by others.
new=$(umask 077 && mktemp "$agents/.$label.XXXXXX")
trap 'rm -f -- "$new"' EXIT
printf '%s\n' "$agent" >"$new"
plutil -lint -s "$new" || die "the agent came out malformed, nothing was installed"
chmod 0600 "$new"
mv -f -- "$new" "$target"
trap - EXIT

printf 'Installed %s\n' "$target"
plutil -lint "$target"
print_notes
print_commands
