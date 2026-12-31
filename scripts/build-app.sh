#!/usr/bin/env bash
#
# Builds Keeno.app, a Mac app that opens with a double click and brings its own keeno-brain.
#
#   Contents/MacOS/Keeno           launcher: starts keeno-brain if none answers, then the app
#   Contents/MacOS/keeno-mac-bin   the app (keeno.mac)
#   Contents/Helpers/keeno-brain   the server (keeno.brain)
#   Contents/Helpers/ffmpeg        for Watch Here            }
#   Contents/Helpers/ffprobe       finds its subtitles       } only with
#   Contents/Frameworks/*.dylib    libmpv and what it needs  } --bundle-libs
#   Contents/Resources/Keeno.icns  drawn by this script
#
# Works with macOS's stock bash 3.2 and BSD userland. Needs Xcode's command line tools.

set -euo pipefail
export LC_ALL=C

usage() {
  cat <<'EOF'
usage: scripts/build-app.sh [options]

  --out DIR            where Keeno.app goes (default: out/ in this repository)
  --bundle-libs        put libmpv, ffmpeg, ffprobe and their libraries in the app, so that it runs
                       on a Mac without Homebrew (default)
  --link-homebrew      use Homebrew's mpv and ffmpeg where they are: a small app for this Mac, or
                       for the Homebrew cask, which installs both
  --use-existing-out   package keeno-brain and keeno-mac as they are, and build nothing
  --bin-dir DIR        where those two are (default: out/ in this repository)
  -h, --help           show this help

The app and its keeno-brain say which commit they were built from: $KEENO_BUILD_COMMIT, or else the
one checked out here.

The app is signed ad hoc, not notarized. A bundled app needs the macOS version that Homebrew built
its libraries for, which is the one on this Mac. It also contains GPL software (mpv, ffmpeg, x264,
x265), so whoever passes it on must follow the GPL.
EOF
}

die() { printf 'build-app: %s\n' "$1" >&2; exit 1; }
die_usage() { printf 'build-app: %s\n\n' "$1" >&2; usage >&2; exit 2; }
say() { printf '==> %s\n' "$1"; }

repo=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
homebrew=/opt/homebrew # pkg/player links libmpv from here

out="$repo/out" bin_dir="" bundle_libs=1 use_existing=0
while [ $# -gt 0 ]; do
  case "$1" in
    --out | --bin-dir)
      if [ $# -lt 2 ] || [ -z "$2" ]; then die_usage "$1 needs a value"; fi
      if [ "$1" = --out ]; then out=$2; else bin_dir=$2; fi
      shift
      ;;
    --bundle-libs) bundle_libs=1 ;;
    --link-homebrew) bundle_libs=0 ;;
    --use-existing-out) use_existing=1 ;;
    -h | --help) usage; exit 0 ;;
    *) die_usage "unknown argument: $1" ;;
  esac
  shift
done
if [ -n "$bin_dir" ] && [ "$use_existing" = 0 ]; then die_usage "--bin-dir goes with --use-existing-out"; fi
bin_dir=${bin_dir:-"$repo/out"}

[ "$(uname -s)" = Darwin ] || die "Keeno.app can only be built on a Mac"
[ "$(uname -m)" = arm64 ] || die "Keeno needs Apple Silicon"
for tool in clang codesign iconutil plutil xattr xcrun; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is missing. Run: xcode-select --install"
done

mkdir -p -- "$out"
out=$(cd -- "$out" && pwd -P)
# Beside the result, so that the finished app moves into place in one step.
work=$(mktemp -d "$out/.build-app.XXXXXX")
trap 'rm -rf -- "$work"' EXIT

# ----------------------------------------------------------------- binaries

if [ "$use_existing" = 1 ]; then
  say "Using the binaries in $bin_dir"
else
  if ! command -v blood >/dev/null 2>&1; then PATH="$HOME/.blood/bin:$PATH"; fi
  command -v blood >/dev/null 2>&1 || die "blood is neither on \$PATH nor in ~/.blood/bin"
  bin_dir="$work/bin"
  mkdir -p "$bin_dir"
  say "Building keeno-brain and keeno-mac (release)"
  (
    cd -- "$repo"
    blood build --release keeno.brain.main -o "$bin_dir/keeno-brain"
    blood build --release keeno.mac.main -o "$bin_dir/keeno-mac"
  )
fi
for name in keeno-brain keeno-mac; do
  if [ ! -f "$bin_dir/$name" ] || [ ! -x "$bin_dir/$name" ]; then
    die "no $name in $bin_dir. Leave out --use-existing-out to build it"
  fi
done

version=$(sed -n 's/^ *version: "\([0-9][0-9.]*\)".*/\1/p' "$repo/pkg/mac/package.blood" | head -n 1)
[ -n "$version" ] || die "pkg/mac/package.blood has no version"

# The commit goes into the launcher and Info.plist as it is, so it has to be a plain word.
commit=${KEENO_BUILD_COMMIT:-}
if [ -z "$commit" ] && [ "$(git -C "$repo" rev-parse --show-toplevel 2>/dev/null)" = "$repo" ]; then
  commit=$(git -C "$repo" rev-parse --short HEAD 2>/dev/null) || commit=""
fi
commit=${commit:-unknown}
case "$commit" in *[!A-Za-z0-9._-]*) die "KEENO_BUILD_COMMIT should be a commit, but it is: $commit" ;; esac
[ "${#commit}" -le 64 ] || die "KEENO_BUILD_COMMIT is longer than any commit"

app="$work/Keeno.app"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Helpers" "$contents/Resources"
cp -X "$bin_dir/keeno-mac" "$contents/MacOS/keeno-mac-bin"
cp -X "$bin_dir/keeno-brain" "$contents/Helpers/keeno-brain"

# --------------------------------------------------------------- Info.plist

# LSArchitecturePriority and LSRequiresNativeExecution: the launcher is a script, which has no
# architecture, and macOS might otherwise ask to install Rosetta.
# NSAllowsArbitraryLoads: macOS lets an app, unlike a bare program, use plain HTTP only with numeric
# addresses. A brain that goes by a name may speak it, and so may streams and live channels.
cat >"$contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>Keeno</string>
    <key>CFBundleIconFile</key>
    <string>Keeno.icns</string>
    <key>CFBundleIdentifier</key>
    <string>com.keeno.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Keeno</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$version</string>
    <key>CFBundleVersion</key>
    <string>$version</string>
    <key>KeenoBuildCommit</key>
    <string>$commit</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.entertainment</string>
    <key>LSArchitecturePriority</key>
    <array>
        <string>arm64</string>
    </array>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSRequiresNativeExecution</key>
    <true/>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key>
        <true/>
    </dict>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>Keeno plays from your own server and media on your home network.</string>
    <key>NSNetworkVolumesUsageDescription</key>
    <string>Keeno plays the films in the folders you add to your library.</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSRemovableVolumesUsageDescription</key>
    <string>Keeno plays the films in the folders you add to your library.</string>
    <key>NSRequiresAquaSystemAppearance</key>
    <false/>
</dict>
</plist>
EOF
plutil -lint -s "$contents/Info.plist" || die "Info.plist is malformed"

# ----------------------------------------------------------------- launcher

cat >"$contents/MacOS/Keeno" <<'LAUNCHER'
#!/bin/sh
#
# Opens Keeno. All arguments go to the app.
#
# If the app is to use the brain on this Mac and none answers, this starts the bundled one first. It
# keeps running after the app is closed, for phones, and the next launch finds it. To stop it:
#   pkill -f Keeno.app/Contents/Helpers/keeno-brain
# A brain that is already running is left alone, and so is one that launchd looks after.
# Its log is ~/Library/Logs/Keeno/brain.log, and its data is in ~/Library/Application Support/Keeno.

# Follows symlinks, such as one in a folder on $PATH.
self=$0
while [ -L "$self" ]; do
  link=$(readlink "$self")
  case "$link" in
    /*) self=$link ;;
    *) self=$(dirname "$self")/$link ;;
  esac
done
contents=$(CDPATH='' cd -- "$(dirname "$self")/.." && pwd -P) || exit 1

# What both programs were built from. Whatever opened Keeno may have another one's in its environment.
KEENO_BUILD_COMMIT='@KEENO_BUILD_COMMIT@'
export KEENO_BUILD_COMMIT

# keeno-brain looks for ffmpeg and ffprobe in Homebrew, beside itself, and then on $PATH. An app opened from the
# Finder has a short one.
PATH="${PATH:-/usr/bin:/bin:/usr/sbin:/sbin}:$contents/Helpers"
export PATH

# Names the bundled Vulkan driver. Otherwise Homebrew's, if there is one, would be loaded beside it.
driver="$contents/Resources/vulkan/icd.d/MoltenVK_icd.json"
if [ -f "$driver" ] && [ -z "${VK_DRIVER_FILES:-}" ]; then
  VK_DRIVER_FILES=$driver
  export VK_DRIVER_FILES
fi

healthy() { # healthy SECONDS
  case $(curl -q -fs --noproxy '*' -m "$1" http://127.0.0.1:7878/api/v1/health 2>/dev/null) in
    *'"status":"ok"'*) return 0 ;;
    *) return 1 ;;
  esac
}

# Prints the process id. Neither Control-C in a terminal nor closing it reaches the brain, because
# it has a process group of its own, and it is no child of the app, so it can't become a zombie.
start_brain() {
  log=/dev/null
  if mkdir -p "$HOME/Library/Logs/Keeno" 2>/dev/null && : 2>/dev/null >>"$HOME/Library/Logs/Keeno/brain.log"; then
    log="$HOME/Library/Logs/Keeno/brain.log"
  fi
  (
    set -m
    nohup "$contents/Helpers/keeno-brain" serve --host 127.0.0.1 --port 7878 </dev/null >>"$log" 2>&1 &
    echo $!
  )
}

own_brain=1
[ -z "${KEENO_BRAIN_URL:-}" ] || own_brain=0
for arg in "$@"; do
  case "$arg" in
    --brain | --play | --headless-render | --preview-*) own_brain=0 ;;
  esac
done

if [ "$own_brain" = 1 ] && ! healthy 1; then
  if launchctl print "gui/$(id -u)/com.keeno.brain" >/dev/null 2>&1; then
    brain="" # launchd is about to start it
  else
    brain=$(start_brain)
  fi
  # Up to 2 seconds. After that the app opens anyway, and keeps looking by itself.
  tries=20
  until healthy 0.5 || [ "$tries" = 0 ]; do
    if [ -n "$brain" ] && ! kill -0 "$brain" 2>/dev/null; then break; fi
    tries=$((tries - 1))
    sleep 0.1
  done
fi

exec "$contents/MacOS/keeno-mac-bin" "$@"
LAUNCHER
sed -i '' "s/@KEENO_BUILD_COMMIT@/$commit/" "$contents/MacOS/Keeno"
chmod 755 "$contents/MacOS/Keeno" "$contents/MacOS/keeno-mac-bin" "$contents/Helpers/keeno-brain"
sh -n "$contents/MacOS/Keeno" || die "the launcher is malformed"

# --------------------------------------------------------------------- icon

# Every size is drawn on its own rather than scaled, which keeps the hairlines crisp. The k is made
# of plain shapes, so no font is involved.
say "Drawing the icon"
cat >"$work/icon.c" <<'EOF'
#include <ApplicationServices/ApplicationServices.h>

static CGColorSpaceRef srgb;

static CGColorRef color(unsigned rgb, double alpha) {
    CGFloat c[] = {(rgb >> 16 & 255) / 255.0, (rgb >> 8 & 255) / 255.0, (rgb & 255) / 255.0, alpha};
    return CGColorCreate(srgb, c);
}

static void fill(CGContextRef g, const CGPoint *p, size_t n) {
    CGContextAddLines(g, p, n);
    CGContextClosePath(g);
    CGContextFillPath(g);
}

// Draws the icon on a canvas of 1024 units, with y upwards, at `px` pixels.
static int draw(int px, const char *path) {
    CGContextRef g = CGBitmapContextCreate(NULL, px, px, 8, 0, srgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    if (!g) return 0;
    const double unit = 1024.0 / px; // one pixel
    CGContextScaleCTM(g, 1 / unit, 1 / unit);

    // The tile of Apple's icon grid: 824 wide, 100 from each edge.
    CGPathRef tile = CGPathCreateWithRoundedRect(CGRectMake(100, 100, 824, 824), 185, 185, NULL);
    CGContextSaveGState(g);
    CGContextAddPath(g, tile);
    CGContextClip(g);
    const void *shades[] = {color(0x19161b, 1), color(0x0f0d11, 1)};
    CFArrayRef list = CFArrayCreate(NULL, shades, 2, &kCFTypeArrayCallBacks);
    CGGradientRef night = CGGradientCreateWithColors(srgb, list, NULL);
    CGContextDrawLinearGradient(g, night, CGPointMake(512, 924), CGPointMake(512, 420), kCGGradientDrawsAfterEndLocation);

    // A 1.85:1 frame of hairlines, on whole pixels. Too small to read at 16 pixels.
    if (px >= 32) {
        const double line = fmax(unit, 4), left = round(196 / unit) * unit, width = 1024 - 2 * left;
        const double height = round(width / 1.85 / unit) * unit, bottom = round((512 - height / 2) / unit) * unit;
        CGContextSetFillColorWithColor(g, color(0xe9e4da, px >= 128 ? 0.34 : 0.26));
        CGContextFillRect(g, CGRectMake(left, bottom, width, line));
        CGContextFillRect(g, CGRectMake(left, bottom + height - line, width, line));
        CGContextFillRect(g, CGRectMake(left, bottom + line, line, height - 2 * line));
        CGContextFillRect(g, CGRectMake(left + width - line, bottom + line, line, height - 2 * line));
    }
    CGContextRestoreGState(g);

    // The k breaks out of the frame. Its arms are two blades of an aperture, a sliver apart.
    CGContextSetFillColorWithColor(g, color(0xe9e4da, 1));
    CGContextFillRect(g, CGRectMake(366, 272, 84, 480));
    fill(g, (CGPoint[]){{474, 452}, {474, 560}, {586, 672}, {694, 672}}, 4);
    fill(g, (CGPoint[]){{540, 494}, {594, 548}, {718, 272}, {618, 272}}, 4);

    // Light on the upper edge sets the tile off from a dark Dock.
    if (px >= 64) {
        CGPathRef edge = CGPathCreateWithRoundedRect(CGRectMake(102, 102, 820, 820), 183, 183, NULL);
        CGContextAddPath(g, edge);
        CGContextSetStrokeColorWithColor(g, color(0xe9e4da, 0.10));
        CGContextSetLineWidth(g, 4);
        CGContextStrokePath(g);
    }

    CGImageRef image = CGBitmapContextCreateImage(g);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)strlen(path), false);
    CGImageDestinationRef file = CGImageDestinationCreateWithURL(url, CFSTR("public.png"), 1, NULL);
    if (!image || !file) return 0;
    CGImageDestinationAddImage(file, image, NULL);
    return CGImageDestinationFinalize(file);
}

int main(int argc, char **argv) {
    srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    for (int size = 16; argc == 2 && size <= 512; size *= 2) {
        if (size == 64) continue; // not a size that iconutil knows
        for (int scale = 1; scale <= 2; scale++) {
            char path[4096];
            snprintf(path, sizeof path, "%s/icon_%dx%d%s.png", argv[1], size, size, scale == 2 ? "@2x" : "");
            if (!draw(size * scale, path)) return 1;
        }
    }
    return argc == 2 ? 0 : 2;
}
EOF
mkdir "$work/Keeno.iconset"
clang -std=c11 -O1 -Wall -framework ApplicationServices "$work/icon.c" -o "$work/icon"
"$work/icon" "$work/Keeno.iconset" || die "couldn't draw the icon"
iconutil -c icns "$work/Keeno.iconset" -o "$contents/Resources/Keeno.icns"

# ---------------------------------------------------------------- libraries

# The real tools: /usr/bin has stand-ins, which look them up again on each of a few hundred calls.
otool=$(xcrun -f otool) || die "otool is missing. Run: xcode-select --install"
install_name_tool=$(xcrun -f install_name_tool) || die "install_name_tool is missing. Run: xcode-select --install"

is_system() { case "$1" in /usr/lib/* | /System/Library/*) return 0 ;; *) return 1 ;; esac; }

# headers FILE...: what the files say about loading, as lines of file, kind and value:
# "load" and a library, "rpath" and a folder, or "minos" and a macOS version.
headers() {
  "$otool" -l "$@" | awk -v file="$1" -v OFS='\t' '
    /^[^ \t].*:$/ { file = substr($0, 1, length($0) - 1); next }
    $1 == "cmd" { cmd = $2; next }
    $1 == "minos" { print file, "minos", $2 }
    ($1 == "name" && cmd ~ /^LC_(LOAD|LOAD_WEAK|REEXPORT|LAZY_LOAD|LOAD_UPWARD)_DYLIB$/) || ($1 == "path" && cmd == "LC_RPATH") {
      sub(/^ *(name|path) /, ""); sub(/ \(offset [0-9]+\)$/, "")
      print file, (cmd == "LC_RPATH" ? "rpath" : "load"), $0
    }' | sort -u
}

# Two tables, as lines of key, tab and value, since bash 3.2 has none: the real file behind each
# absolute reference, and behind each name in Frameworks. Asking a program each time takes seconds.
located=$'\n' brought=$'\n'

# look_up TABLE KEY: sets $value, or fails.
look_up() {
  case "$1" in *$'\n'"$2"$'\t'*) ;; *) return 1 ;; esac
  value=${1#*$'\n'"$2"$'\t'}
  value=${value%%$'\n'*}
}

# locate REFERENCE FILE RPATHS: sets $real to the library that FILE calls REFERENCE, with symlinks
# resolved.
locate() {
  local dir=${2%/*} found=$1 try value
  if look_up "$located" "$1"; then real=$value; return; fi
  case "$1" in
    @loader_path/*) found="$dir/${1#@loader_path/}" ;;
    @rpath/*)
      while IFS= read -r try; do
        case "$try" in @loader_path*) try="$dir${try#@loader_path}" ;; esac
        if [ -f "$try/${1#@rpath/}" ]; then found="$try/${1#@rpath/}"; break; fi
      done <<EOF
$3
$dir
$homebrew/lib
EOF
      ;;
  esac
  [ -f "$found" ] || die "$2 needs $1, which isn't there"
  real=$(realpath "$found")
  case "$1" in /*) located="$located$1"$'\t'"$real"$'\n' ;; esac
}

# adopt FILE ORIGINAL [ARGS...]: brings everything that FILE, a copy of ORIGINAL, loads from outside
# macOS into Frameworks, and makes FILE look for it there. ARGS are more for install_name_tool.
adopt() {
  local file=$1 original=$2 kind value name rpaths="" loads=""
  shift 2
  while IFS=$'\t' read -r _ kind value; do
    case "$kind" in
      load) is_system "$value" || loads="$loads$value"$'\n' ;;
      rpath)
        rpaths="$rpaths$value"$'\n'
        case "$value" in @* | /usr/lib/*) ;; *) set -- "$@" -delete_rpath "$value" ;; esac
        ;;
    esac
  done <<EOF
$(headers "$original")
EOF
  while IFS= read -r value; do
    [ -n "$value" ] || continue
    locate "$value" "$original" "$rpaths"
    # Named after the file itself, since two names for one library would load it twice.
    name=${real##*/}
    bring "$real" "$name"
    set -- "$@" -change "$value" "@executable_path/../Frameworks/$name"
  done <<EOF
$loads
EOF
  [ $# -gt 0 ] || return 0
  # In the background, eight at a time. Each works on a file of its own.
  edit "$file" "$@" &
  edits=$((edits + 1))
  if [ $((edits % 8)) = 0 ]; then wait; fi
}

# edit FILE ARGS...: quiet unless it fails, because it warns that the signature is now invalid.
edits=0
edit() {
  local file=$1 log
  log="$work/edits/${1##*/}"
  shift
  if "$install_name_tool" "$@" "$file" 2>"$log"; then rm -f -- "$log"; fi
}

# bring REAL NAME: copies a library into Frameworks, once, and queues it to be adopted.
bring() {
  local value
  if look_up "$brought" "$2"; then
    [ "$value" = "$1" ] || die "two libraries are called $2: $value and $1"
    return 0
  fi
  brought="$brought$2"$'\t'"$1"$'\n'
  cp -X "$1" "$contents/Frameworks/$2"
  chmod 755 "$contents/Frameworks/$2"
  printf '%s\t%s\n' "$2" "$1" >>"$work/queue"
}

if [ "$bundle_libs" = 1 ]; then
  say "Bundling libmpv, ffmpeg and their libraries"
  for file in "$homebrew/bin/ffmpeg" "$homebrew/bin/ffprobe" "$homebrew/lib/libMoltenVK.dylib"; do
    [ -f "$file" ] || die "$file is missing. Run: brew install mpv ffmpeg molten-vk"
  done
  mkdir "$contents/Frameworks" "$work/edits"
  : >"$work/queue"
  for name in ffmpeg ffprobe; do
    cp -X "$homebrew/bin/$name" "$contents/Helpers/$name"
    chmod 755 "$contents/Helpers/$name"
  done
  adopt "$contents/MacOS/keeno-mac-bin" "$bin_dir/keeno-mac"
  adopt "$contents/Helpers/keeno-brain" "$bin_dir/keeno-brain"
  for name in ffmpeg ffprobe; do adopt "$contents/Helpers/$name" "$(realpath "$homebrew/bin/$name")"; done

  # mpv draws with Vulkan, whose loader finds its Metal driver through this file. See the launcher.
  bring "$(realpath "$homebrew/lib/libMoltenVK.dylib")" libMoltenVK.dylib
  mkdir -p "$contents/Resources/vulkan/icd.d"
  cat >"$contents/Resources/vulkan/icd.d/MoltenVK_icd.json" <<'EOF'
{
    "file_format_version": "1.0.0",
    "ICD": {
        "library_path": "../../../Frameworks/libMoltenVK.dylib",
        "api_version": "1.4.0",
        "is_portability_driver": true
    }
}
EOF

  # The queue grows while it is read, until no library needs another.
  while IFS=$'\t' read -r name original; do
    adopt "$contents/Frameworks/$name" "$original" -id "@executable_path/../Frameworks/$name"
  done <"$work/queue"
  wait
  for log in "$work/edits"/*; do
    [ -e "$log" ] || continue
    cat "$log" >&2
    die "couldn't change ${log##*/}"
  done
fi

# Everything must load what is in the app or part of macOS, or, without bundling, what is on this Mac.
newest=0
programs=()
while IFS= read -r file; do programs+=("$file"); done <<EOF
$(find "$contents" -type f \( -path '*/Helpers/*' -o -path '*/Frameworks/*' -o -name keeno-mac-bin \))
EOF
headers "${programs[@]}" >"$work/headers"
while IFS=$'\t' read -r file kind value; do
  case "$kind:$value" in
    minos:*) if [ "${value%%.*}" -gt "$newest" ]; then newest=${value%%.*}; fi ;;
    load:/usr/lib/* | load:/System/Library/* | rpath:*) ;;
    load:@executable_path/../Frameworks/*)
      [ -f "$contents/Frameworks/${value##*/}" ] || die "${file##*/} needs $value, which isn't in the app"
      ;;
    load:*)
      [ "$bundle_libs" = 0 ] || die "${file##*/} still loads $value"
      [ -f "$value" ] || die "${file##*/} needs $value. Run: brew install mpv ffmpeg"
      ;;
  esac
done <"$work/headers"
[ "$newest" -gt 0 ] || die "couldn't read what the programs load"

# ---------------------------------------------------------------- signature

say "Signing"
xattr -cr "$app"
codesign --force --deep --sign - "$app" 2>"$work/sign.log" || { cat "$work/sign.log" >&2; die "couldn't sign the app"; }
codesign --verify --deep --strict "$app" || die "the signature doesn't hold"

# ------------------------------------------------------------------- finish

target="$out/Keeno.app"
if [ -e "$target" ] || [ -L "$target" ]; then
  id=$(plutil -extract CFBundleIdentifier raw -o - "$target/Contents/Info.plist" 2>/dev/null) || id=""
  [ "$id" = com.keeno.app ] || die "$target is something else, so it stays. Move it away, or use --out"
  mv -- "$target" "$work/old.app"
fi
mv -- "$app" "$target"

say "Built $target ($version, commit $commit, $(du -sh "$target" | awk '{ print $1 }'))"
if [ "$newest" -gt 15 ]; then
  echo "note: its libraries were built for macOS $newest. On an older one it may not open."
fi
if pgrep -f "$target/Contents/Helpers/keeno-brain" >/dev/null 2>&1; then
  echo "note: the keeno-brain of the previous build is still running. To stop it:"
  echo "      pkill -f Keeno.app/Contents/Helpers/keeno-brain"
fi
