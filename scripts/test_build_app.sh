#!/usr/bin/env bash
#
# Tests scripts/build-app.sh: packages Keeno.app both ways, inspects and runs it, and tries its
# launcher. Everything goes to a temporary folder. The keeno-brain on port 7878, the workspace's out/
# and the library of whoever runs this are never touched, and no window opens.
#
# usage: scripts/test_build_app.sh [--use-existing-out [--bin-dir DIR]] [--app APP] [--skip-render]
#
#   --use-existing-out   test with the keeno-brain and keeno-mac in out/, or in DIR. Otherwise it
#                        makes release builds first, which takes a minute or so
#   --app APP            test this Keeno.app, made with --bundle-libs, instead of bundling another
#   --skip-render        draw nothing, for a Mac without a GPU, such as a virtual one. All else is
#                        still checked

set -euo pipefail
export LC_ALL=C

cd -- "$(dirname "$0")/.."
build="$PWD/scripts/build-app.sh"
usage() { sed -n '7,13s/^# \{0,1\}//p' "$0"; }
die_usage() { printf 'test_build_app: %s\n\n' "$1" >&2; usage >&2; exit 2; }
existing=0 render=1 bins="" given=""
while [ $# -gt 0 ]; do
  case "$1" in
    --bin-dir | --app)
      if [ $# -lt 2 ] || [ -z "$2" ]; then die_usage "$1 needs a value"; fi
      [ -d "$2" ] || die_usage "$2 is not a folder"
      if [ "$1" = --app ]; then given=$(cd -- "$2" && pwd -P); else bins=$(cd -- "$2" && pwd -P); fi
      shift
      ;;
    --use-existing-out) existing=1 ;;
    --skip-render) render=0 ;;
    -h | --help) usage; exit 0 ;;
    *) die_usage "unknown argument: $1" ;;
  esac
  shift
done
if [ -n "$bins" ] && [ "$existing" = 0 ]; then die_usage "--bin-dir goes with --use-existing-out"; fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/keeno-app-test.XXXXXX")
tmp=$(cd -- "$tmp" && pwd -P)
cleanup() {
  pkill -f "$tmp/.*/Helpers/keeno-brain" 2>/dev/null || true
  rm -rf -- "$tmp"
}
trap cleanup EXIT
unset KEENO_BRAIN_URL KEENO_BUILD_COMMIT KEENO_DATA_DIR VK_DRIVER_FILES TMDB_BEARER_TOKEN

# Each group of checks runs in the background and writes a report of its own.
ok() { printf 'ok   - %s\n' "$1"; }
not_ok() { printf 'FAIL - %s\n' "$1"; }
check() { # check NAME COMMAND...
  local name=$1 log
  log=$(mktemp "$tmp/log.XXXXXX")
  shift
  if "$@" >"$log" 2>&1; then ok "$name"; else not_ok "$name"; tail -n 20 "$log" | sed 's/^/       | /'; fi
}
same() { [ "$1" = "$2" ] || { printf 'expected: %s\n     got: %s\n' "$2" "$1"; return 1; }; }

# ------------------------------------------------------------------ the app

plist_says() { same "$(plutil -extract "$2" raw -o - "$1/Contents/Info.plist")" "$3"; }

# The same commit in both places, and one that git knows. A given app may be from an earlier one.
knows_its_commit() { # knows_its_commit APP
  local commit
  commit=$(plutil -extract KeenoBuildCommit raw -o - "$1/Contents/Info.plist") || return 1
  grep -qx "KEENO_BUILD_COMMIT='$commit'" "$1/Contents/MacOS/Keeno" || { echo "the launcher doesn't say $commit"; return 1; }
  [ "$commit" != unknown ] && git rev-parse --verify --quiet "$commit^{commit}"
}

icon_is_whole() {
  local set="$tmp/$2.iconset"
  iconutil -c iconset "$1/Contents/Resources/Keeno.icns" -o "$set" &&
    same "$(find "$set" -name '*.png' | wc -l | tr -d ' ')" 10 &&
    same "$(sips -g pixelWidth "$set/icon_512x512@2x.png" | awk '/pixelWidth/ { print $2 }')" 1024
}

# Every library is part of macOS, or in the app (bundled) or on this Mac (linked).
links_hold() {
  local app=$1 mode=$2 file ref bad=0 seen=0
  while IFS= read -r file; do
    while IFS= read -r ref; do
      seen=$((seen + 1))
      case "$mode:$ref" in
        *:/usr/lib/* | *:/System/Library/*) ;;
        bundled:@executable_path/../Frameworks/*) [ -f "$app/Contents/Frameworks/${ref##*/}" ] || { echo "$file: missing $ref"; bad=1; } ;;
        linked:/*) [ -f "$ref" ] || { echo "$file: missing $ref"; bad=1; } ;;
        *) echo "$file: unexpected $ref"; bad=1 ;;
      esac
    done < <(otool -L "$file" | sed -n 's/^[[:space:]]\{1,\}\(.*\) (compatibility.*/\1/p')
  done < <(find "$app/Contents" -type f \( -name '*.dylib' -o -path '*/Helpers/*' -o -name keeno-mac-bin \))
  [ "$bad" = 0 ] && [ "$seen" -gt 20 ]
}

renders() { # renders APP PNG, through the launcher, with a relative path as a terminal would give it
  local size
  mkdir -p "$(dirname "$2")"
  (cd -- "$(dirname "$2")" && HOME="$tmp/home" "$1/Contents/MacOS/Keeno" --preview-home --headless-render "$(basename "$2")" --frames 3) || return 1
  same "$(head -c 8 "$2" | od -An -tx1 | tr -d ' \n')" 89504e470d0a1a0a || return 1
  same "$(sips -g pixelWidth -g pixelHeight "$2" | awk '/pixel/ { printf "%s ", $2 }')" "2560 1600 " || return 1
  size=$(wc -c <"$2" | tr -d ' ')
  # An empty window compresses to a few kilobytes.
  [ "$size" -gt 100000 ] || { echo "only $size bytes"; return 1; }
}

# Loads the app and all it links to. Without a GPU it can only be asked for something it refuses.
opens_the_app() {
  local rc=0
  if [ "$render" = 1 ]; then
    "$1/Contents/MacOS/keeno-mac-bin" --preview-home --headless-render "$tmp/loaded.png" --frames 3
  else
    "$1/Contents/MacOS/keeno-mac-bin" --brain nonsense || rc=$?
    same "$rc" 2
  fi
}

# What macOS really loads, which includes what a library opens by itself.
stays_in_the_app() {
  local loaded="$tmp/loaded"
  {
    DYLD_PRINT_LIBRARIES=1 opens_the_app "$1" &&
    DYLD_PRINT_LIBRARIES=1 "$1/Contents/Helpers/ffmpeg" -v error -f lavfi -i testsrc=d=0.1 -f null - &&
    DYLD_PRINT_LIBRARIES=1 "$1/Contents/Helpers/ffprobe" -v error -f lavfi -i testsrc=d=0.1 &&
    DYLD_PRINT_LIBRARIES=1 "$1/Contents/Helpers/keeno-brain" --version
  } >"$loaded" 2>&1 || { tail -n 5 "$loaded"; return 1; }
  grep -q 'Frameworks/libmpv' "$loaded" && ! grep '^dyld.*homebrew' "$loaded"
}

# With the environment of an app that was opened from the Finder, where nothing of Homebrew's is found.
brings_ffprobe() { # brings_ffprobe APP
  local helpers="$1/Contents/Helpers" libraries film="$tmp/probed.mkv"
  local bare=(env -i "HOME=$tmp/home" PATH=/usr/bin:/bin)
  [ -f "$helpers/ffprobe" ] && [ -x "$helpers/ffprobe" ] || { echo "no ffprobe beside ffmpeg"; return 1; }
  libraries=$(otool -L "$helpers/ffprobe" | tail -n +2 | awk '{ print $1 }') || return 1
  grep -q '^@executable_path/../Frameworks/libavformat' <<<"$libraries" || { echo "it brings no libavformat: $libraries"; return 1; }
  ! grep -Ev '^(@executable_path/\.\./Frameworks/|/usr/lib/|/System/Library/)' <<<"$libraries" || return 1
  codesign --verify --strict "$helpers/ffprobe" || return 1
  "${bare[@]}" "$helpers/ffmpeg" -v error -y -f lavfi -i testsrc=d=0.2 -f lavfi -i sine=d=0.2 -c:v mpeg4 -c:a aac "$film" || return 1
  same "$("${bare[@]}" "$helpers/ffprobe" -v error -show_entries stream=codec_type -of csv=p=0 "$film" | tr '\n' ' ')" "video audio "
}

inspect() { # inspect MODE
  local app="$tmp/$1/Keeno.app" pair
  check "$1: Info.plist is valid" plutil -lint "$app/Contents/Info.plist"
  for pair in CFBundleIdentifier=com.keeno.app CFBundleName=Keeno CFBundleExecutable=Keeno \
    CFBundleIconFile=Keeno.icns LSMinimumSystemVersion=15.0 NSHighResolutionCapable=true \
    NSRequiresAquaSystemAppearance=false; do
    check "$1: $pair" plist_says "$app" "${pair%%=*}" "${pair#*=}"
  done
  check "$1: knows its commit" knows_its_commit "$app"
  check "$1: signature holds" codesign --verify --deep --strict "$app"
  check "$1: icon has every size" icon_is_whole "$app" "$1"
  check "$1: no broken links" links_hold "$app" "$1"
  if [ "$render" = 1 ]; then check "$1: renders Home at 2560x1600" renders "$app" "$tmp/$1-png/home.png"; fi
  if [ "$1" = bundled ]; then
    check "$1: loads nothing from Homebrew" stays_in_the_app "$app"
    check "$1: brings an ffprobe that runs without Homebrew" brings_ffprobe "$app"
  fi
}

# ------------------------------------------------------------- the launcher

# A copy of the launcher among stand-ins, which note down how they were called.
stage() {
  s="$tmp/launcher/$1"
  mkdir -p "$s/Keeno.app/Contents/MacOS" "$s/Keeno.app/Contents/Helpers" "$s/bin" "$s/home"
  cp "$tmp/linked/Keeno.app/Contents/MacOS/Keeno" "$s/Keeno.app/Contents/MacOS/Keeno"
  cat >"$s/bin/curl" <<EOF
#!/bin/sh
echo asked >>"$s/curl"
[ -e "$s/healthy" ] && echo '{"status":"ok","version":"0.1.0"}'
EOF
  cat >"$s/bin/launchctl" <<EOF
#!/bin/sh
[ -e "$s/agent" ]
EOF
  cat >"$s/Keeno.app/Contents/Helpers/keeno-brain" <<EOF
#!/bin/sh
echo "\$*" >>"$s/brain"
printf '%s' "\$KEENO_BUILD_COMMIT" >"$s/brain-commit"
echo listening
[ ! -e "$s/broken" ] || exit 1
touch "$s/healthy"
EOF
  cat >"$s/Keeno.app/Contents/MacOS/keeno-mac-bin" <<EOF
#!/bin/sh
printf '%s' "\$VK_DRIVER_FILES" >"$s/driver"
printf '%s' "\$KEENO_BUILD_COMMIT" >"$s/app-commit"
printf '[%s]' "\$@" >"$s/app"
EOF
  chmod +x "$s"/bin/* "$s"/Keeno.app/Contents/*/*
}
launch() { HOME="$s/home" PATH="$s/bin:/usr/bin:/bin" "$s/Keeno.app/Contents/MacOS/Keeno" "$@"; }
opened_with() { same "$(cat "$s/app")" "$1"; }

starts_a_brain() {
  stage start
  launch --art-dir "a b" || return 1
  opened_with '[--art-dir][a b]' && same "$(cat "$s/brain")" "serve --host 127.0.0.1 --port 7878" &&
    same "$(cat "$s/home/Library/Logs/Keeno/brain.log")" listening
}
tells_both_the_commit() {
  local commit
  commit=$(plutil -extract KeenoBuildCommit raw -o - "$tmp/linked/Keeno.app/Contents/Info.plist") || return 1
  stage commit
  # As when an older Keeno opens the one that replaced it.
  KEENO_BUILD_COMMIT=0ld0ld0 launch && same "$(cat "$s/brain-commit")" "$commit" && same "$(cat "$s/app-commit")" "$commit"
}
leaves_a_running_brain() { stage running; touch "$s/healthy"; launch && opened_with '[]' && [ ! -e "$s/brain" ]; }
leaves_it_to_launchd() { stage agent; touch "$s/agent"; launch && opened_with '[]' && [ ! -e "$s/brain" ]; }
opens_without_a_brain() { stage broken; touch "$s/broken"; launch && opened_with '[]' && [ -e "$s/brain" ] && [ "$(wc -l <"$s/curl")" -lt 10 ]; }
starts_none_for() { # starts_none_for NAME ARGS...
  stage "$1"
  shift
  launch "$@" && [ ! -e "$s/brain" ] && [ ! -e "$s/curl" ] && opened_with "$(printf '[%s]' "$@")"
}
heeds_brain_url() { stage url; KEENO_BRAIN_URL=http://example.test launch && opened_with '[]' && [ ! -e "$s/brain" ]; }
# Else the Vulkan loader would load Homebrew's driver beside the bundled one.
names_the_driver() {
  local icd
  stage driver
  launch --play x && same "$(cat "$s/driver")" "" || return 1
  icd="$s/Keeno.app/Contents/Resources/vulkan/icd.d"
  mkdir -p "$icd"
  cp "$tmp/bundled/Keeno.app/Contents/Resources/vulkan/icd.d/MoltenVK_icd.json" "$icd/"
  launch --play x && same "$(cat "$s/driver")" "$icd/MoltenVK_icd.json"
}
follows_symlinks() {
  stage link
  touch "$s/healthy"
  ln -s ../Keeno.app/Contents/MacOS/Keeno "$s/bin/keeno"
  HOME="$s/home" PATH="$s/bin:/usr/bin:/bin" keeno --film x && opened_with '[--film][x]'
}

# The real keeno-brain and curl, on a free port, with an empty home folder.
runs_the_real_brain() {
  local port=0 try found pid
  stage real
  mv "$s/bin/curl" "$s/fake-curl"
  cp "$tmp/bundled/Keeno.app/Contents/Helpers/keeno-brain" "$s/Keeno.app/Contents/Helpers/keeno-brain"
  for try in 1 2 3 4 5 6 7 8 9; do
    port=$((20000 + (RANDOM + try) % 20000))
    nc -z 127.0.0.1 "$port" 2>/dev/null || break
  done
  sed -i '' "s/7878/$port/g" "$s/Keeno.app/Contents/MacOS/Keeno"
  launch && launch || return 1
  found=$(pgrep -f "$s/Keeno.app/Contents/Helpers/keeno-brain") || { cat "$s/home/Library/Logs/Keeno/brain.log"; return 1; }
  # Two launches, one brain, which outlives both and belongs to launchd.
  pid=$found
  same "$(printf '%s\n' "$found" | wc -l | tr -d ' ')" 1 && same "$(ps -o ppid= -p "$pid" | tr -d ' ')" 1 || return 1
  curl -fs -m 5 "http://127.0.0.1:$port/api/v1/health" >"$s/health" && grep '"status":"ok"' "$s/health" || return 1
  grep "\"build_commit\":\"$(plutil -extract KeenoBuildCommit raw -o - "$tmp/linked/Keeno.app/Contents/Info.plist")\"" "$s/health" || { cat "$s/health"; return 1; }
  [ -f "$s/home/Library/Application Support/Keeno/keeno.db" ] || return 1
  kill "$pid"
  for try in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$pid" 2>/dev/null || return 0; sleep 0.2; done
  echo "keeno-brain didn't stop"
  return 1
}

try_launcher() {
  check "launcher: starts a brain if none answers" starts_a_brain
  check "launcher: tells the brain and the app their commit" tells_both_the_commit
  check "launcher: leaves a running brain alone" leaves_a_running_brain
  check "launcher: leaves the brain to launchd" leaves_it_to_launchd
  check "launcher: opens even if the brain can't start" opens_without_a_brain
  check "launcher: no brain for a preview" starts_none_for preview --preview-home --headless-render x.png --frames 3
  check "launcher: no brain with --brain" starts_none_for brain --brain http://127.0.0.1:1
  check "launcher: no brain with --play" starts_none_for play --play "a film.mkv"
  check "launcher: no brain with KEENO_BRAIN_URL" heeds_brain_url
  check "launcher: works through a symlink" follows_symlinks
}

try_launcher_for_real() {
  check "launcher: runs the real brain, once" runs_the_real_brain
  check "launcher: names the bundled Vulkan driver" names_the_driver
}

refuses_a_stranger() {
  mkdir -p "$tmp/stranger/Keeno.app"
  echo mine >"$tmp/stranger/Keeno.app/file"
  ! "$build" --link-homebrew --use-existing-out --bin-dir "$bins" --out "$tmp/stranger" &&
    same "$(cat "$tmp/stranger/Keeno.app/file")" mine && same "$(ls -A "$tmp/stranger")" Keeno.app
}
refuses_nonsense() { ! KEENO_BUILD_COMMIT="a'b" "$build" --link-homebrew --use-existing-out --bin-dir "$bins" --out "$tmp/none" && ! "$build" --nonsense && ! "$build" --out && ! "$build" --use-existing-out --bin-dir "$tmp/none" --out "$tmp/none"; }

# --------------------------------------------------------------------- main

mkdir "$tmp/home"
if [ "$existing" = 1 ]; then
  bins=${bins:-"$PWD/out"}
  "$build" --link-homebrew --use-existing-out --bin-dir "$bins" --out "$tmp/linked"
else
  bins="$tmp/bins"
  mkdir "$bins"
  "$build" --link-homebrew --out "$tmp/linked"
  # Not bundled, so these are as they were built.
  cp "$tmp/linked/Keeno.app/Contents/MacOS/keeno-mac-bin" "$bins/keeno-mac"
  cp "$tmp/linked/Keeno.app/Contents/Helpers/keeno-brain" "$bins/keeno-brain"
fi

# What needs only the linked app is checked while the bundled one is made.
inspect linked >"$tmp/report.1" 2>&1 &
try_launcher >"$tmp/report.2" 2>&1 &
{
  check "build-app: refuses to replace something else" refuses_a_stranger
  check "build-app: refuses bad arguments" refuses_nonsense
} >"$tmp/report.3" 2>&1 &
if [ -n "$given" ]; then
  mkdir "$tmp/bundled"
  ditto "$given" "$tmp/bundled/Keeno.app"
else
  "$build" --bundle-libs --use-existing-out --bin-dir "$bins" --out "$tmp/bundled"
fi
inspect bundled >"$tmp/report.4" 2>&1 &
try_launcher_for_real >"$tmp/report.5" 2>&1 &
wait
cat "$tmp"/report.[1-5]

passed=$(cat "$tmp"/report.[1-5] | grep -c '^ok ' || true)
failed=$(cat "$tmp"/report.[1-5] | grep -c '^FAIL ' || true)
if [ "$render" = 1 ]; then expected=42; else expected=40; echo "skip - the 2 checks that draw"; fi
echo "$passed passed, $failed failed"
# The count catches a group that died before its last check.
[ "$failed" = 0 ] && [ "$passed" = "$expected" ]
