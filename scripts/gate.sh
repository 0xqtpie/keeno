#!/usr/bin/env bash
#
# Keeno finish gate: Blood toolchain checks + static safety checks.
# Runs every check, then exits 0 if all passed, 1 if any failed, 2 on bad usage.
# Works with macOS's stock bash 3.2 and BSD userland.

set -euo pipefail
export LC_ALL=C

usage() {
  cat <<'EOF'
usage: scripts/gate.sh [--static-only | --headless PNG] [--root DIR]

  --static-only    run only the static safety checks (no Blood toolchain needed)
  --headless PNG   also build keeno.mac.main and render a headless PNG to PNG
  --root DIR       check DIR instead of this repository (used by test_gate.sh)
EOF
}

die_usage() {
  printf 'gate: %s\n' "$1" >&2
  usage >&2
  exit 2
}

static_only=0
headless=""
root=""
while [ $# -gt 0 ]; do
  case "$1" in
    --static-only) static_only=1 ;;
    --headless | --root)
      if [ $# -lt 2 ] || [ -z "$2" ]; then die_usage "$1 needs a value"; fi
      if [ "$1" = --root ]; then root=$2; else headless=$2; fi
      shift
      ;;
    -h | --help) usage; exit 0 ;;
    *) die_usage "unknown argument: $1" ;;
  esac
  shift
done
if [ "$static_only" = 1 ] && [ -n "$headless" ]; then
  die_usage "--static-only and --headless cannot be combined"
fi

# Resolve against the caller's directory before changing to the root.
case "$headless" in
  "" | /*) ;;
  *) headless="$PWD/$headless" ;;
esac
if [ -n "$root" ]; then
  [ -d "$root" ] || die_usage "--root is not a directory: $root"
  cd -- "$root"
else
  cd -- "$(dirname "$0")/.."
fi
root=$(pwd -P)

if ! command -v blood >/dev/null 2>&1; then
  PATH="$HOME/.blood/bin:$PATH"
  export PATH
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/keeno-gate.XXXXXX")
trap 'rm -rf "$work"' EXIT

failures=0
pass() { printf '[PASS] %s\n' "$1"; }
skip() { printf '[SKIP] %s\n' "$1"; }
fail() {
  printf '[FAIL] %s\n' "$1"
  failures=$((failures + 1))
}
indent() { sed 's/^/       /'; }

# ---------------------------------------------------------------- file list

# Tracked plus untracked-but-not-ignored files. Outside a git checkout (test
# fixtures), every file. The "./" prefix keeps odd names from being read as
# options by grep or as assignments by awk.
list_files() {
  if [ "$(git rev-parse --show-toplevel 2>/dev/null || true)" = "$root" ]; then
    git ls-files -z --cached --others --exclude-standard
  else
    find . -name .git -prune -o -type f -print0
  fi
}

secret_files=()
blood_files=()
collect_files() {
  local f
  list_files >"$work/files" || return 1
  while IFS= read -r -d '' f; do
    f=${f#./}
    [ -f "$f" ] || continue # deleted in the worktree, or a submodule
    case "$f" in
      pkg/*.blood) blood_files+=("./$f") ;;
    esac
    case "$f" in
      package.lock | */package.lock | scripts/test_gate.sh | design/assets/*) ;;
      *) secret_files+=("./$f") ;;
    esac
  done <"$work/files"
}

# ------------------------------------------------------------- Blood lexing

# Splits each Blood line into `code` (comments removed, string text blanked,
# "${...}" interpolations kept), `text` (comments removed, strings kept) and
# `comment`. Handles r"", """ blocks and '"' literals. Callers append rules.
# shellcheck disable=SC2016
blood_lexer='
  function top() { return sp > 0 ? stack[sp] : "" }
  function lex(line,   i, c, n, s, prev) {
    code = ""; text = ""; comment = ""; n = length(line)
    for (i = 1; i <= n; i++) {
      c = substr(line, i, 1); s = top()
      if (s == "str" || s == "raw" || s == "block") {
        if (s == "str" && c == "\\") { text = text substr(line, i, 2); i++; continue }
        if (s != "raw" && substr(line, i, 2) == "${") {
          stack[++sp] = "code"; braces[sp] = 0
          code = code " "; text = text "${"; i++; continue
        }
        if (s == "block" && substr(line, i, 3) == "\"\"\"") {
          sp--; code = code "\""; text = text "\"\"\""; i += 2; continue
        }
        if (s != "block" && c == "\"") { sp--; code = code "\"" }
        text = text c
        continue
      }
      if (substr(line, i, 2) == "//") { comment = substr(line, i); break }
      if (c == "\047") {
        s = substr(line, i, 4)
        if (s ~ /^\047\\.\047/) { code = code "\047\047"; text = text s; i += 3; continue }
        if (s ~ /^\047[^\\]\047/) { code = code "\047\047"; text = text substr(s, 1, 3); i += 2; continue }
      }
      if (substr(line, i, 3) == "\"\"\"") {
        stack[++sp] = "block"; code = code "\""; text = text "\"\"\""; i += 2; continue
      }
      if (c == "\"") {
        prev = substr(line, 1, i - 1)
        stack[++sp] = (prev ~ /(^|[^A-Za-z0-9_])r$/) ? "raw" : "str"
      } else if (s == "code" && c == "{") {
        braces[sp]++
      } else if (s == "code" && c == "}") {
        if (braces[sp] == 0) { sp--; code = code " "; text = text c; continue }
        braces[sp]--
      }
      code = code c; text = text c
    }
    if (top() == "str" || top() == "raw") sp--
  }
  FNR == 1 { sp = 0 }
  { lex($0) }
'

# ------------------------------------------------------------ static checks

check_core_caps() {
  local name="pure core: pkg/core declares caps: []" file=pkg/core/package.blood
  if [ ! -f "$file" ]; then
    skip "$name (no $file yet)"
    return
  fi
  # Only the Package-level field counts, not a Dep's caps or test_caps.
  # shellcheck disable=SC2016
  if awk "$blood_lexer"'
    {
      for (i = 1; i <= length(code); i++) {
        c = substr(code, i, 1)
        if (c == "}") depth--
        if (depth == 1) {
          body = body c
          if (!line && body ~ /(^|[^A-Za-z0-9_])caps[ \t]*:$/) line = FNR
        }
        if (c == "{") depth++
      }
      body = body " "
    }
    END {
      if (body ~ /(^|[^A-Za-z0-9_])caps[ \t]*:[ \t]*\[[ \t]*\]/) exit 0
      if (line) printf "%s:%d: caps must be exactly []\n", FILENAME, line
      else printf "%s:1: Package has no caps field; add caps: []\n", FILENAME
      exit 1
    }
  ' "$file" >"$work/caps" 2>&1; then
    pass "$name"
  else
    fail "$name"
    indent <"$work/caps"
  fi
}

check_tls() {
  local name="no unaudited TLS (tls, tls.io, http.tls, live http.Client) under pkg/"
  if [ ${#blood_files[@]} -eq 0 ]; then
    skip "$name (no .blood files yet)"
    return
  fi
  # Blood has no imports: code reaches a package by its dotted path, and
  # manifests by Dep name. `Grant { via: ["http", "tls"] }` is allowed, because
  # the plain http package cannot be used without it. So are http.Client itself,
  # its Stub and its wrappers; the transports listed here do HTTPS through
  # pkg/tls, and Bearer sends a secret over one of them.
  # Never prints the source line: it could hold a pasted credential.
  # shellcheck disable=SC2016
  if ! awk "$blood_lexer"'
    function report(category) { printf "%s:%d: %s\n", substr(FILENAME, 3), FNR, category }
    FNR == 1 { pending = "" }
    comment ~ /gate:allow-tls/ { pending = ""; next }
    code ~ /(^|[^A-Za-z0-9_.])(http\.)?tls\.[A-Za-z_]/ ||
    code ~ /(^|[^A-Za-z0-9_.])http\.tls([^A-Za-z0-9_]|$)/ { report("unaudited TLS package"); next }
    code ~ /(^|[^A-Za-z0-9_.])http\.(Client\.(Host|Live|Bearer|Reactor|ReactorWithTls)|ClientFetch)([^A-Za-z0-9_]|$)/ {
      report("live http.Client transport"); next
    }
    FILENAME ~ /\/package\.blood$/ {
      # `pending` carries an unfinished "name:" over line breaks and comments.
      field = pending " " text; pending = ""
      if (field ~ /(^|[^A-Za-z0-9_])name[[:space:]]*:[[:space:]]*"(http\.)?tls(\.[A-Za-z0-9_.-]+)?"/ ||
          field ~ /"([^"]*\/)?pkg\/(http\/)?tls["\/]/) report("unaudited TLS dependency")
      else if (match(field, /(^|[^A-Za-z0-9_])name[[:space:]]*(:[[:space:]]*)?$/)) pending = substr(field, RSTART)
    }
  ' "${blood_files[@]}" >"$work/tls" 2>&1; then
    fail "$name (scan error)"
    indent <"$work/tls"
  elif [ -s "$work/tls" ]; then
    fail "$name"
    indent <"$work/tls"
    echo "use keeno.net.HttpsClient (NSURLSession) instead" | indent
  else
    pass "$name (${#blood_files[@]} files)"
  fi
}

# scan_secret LABEL PATTERN [FILTER]: appends "file:line: LABEL" per match.
# Never prints the matched text, so gate logs are safe to paste into a PR.
scan_secret() {
  local label=$1 pattern=$2 filter=${3:-1} rc=0
  grep -nHIE --null -e "$pattern" -- "${secret_files[@]}" >"$work/matches" || rc=$?
  [ "$rc" -le 1 ] || return 1
  # shellcheck disable=SC2016
  tr '\0' '\t' <"$work/matches" | awk -v label="$label" '
    function looks_real(t,   bare, digits, first) {
      if (length(t) < 20) return 0
      bare = t; gsub(/[-_]/, "", bare)
      first = substr(bare, 1, 1); digits = bare
      while (substr(digits, 1, 1) == first && digits != "") digits = substr(digits, 2)
      if (digits == "") return 0 # one repeated character, such as 0000 or xxxx
      if (length(bare) >= 32 && bare ~ /^[0-9A-Fa-f]+$/) return 1
      digits = t; gsub(/[^0-9]/, "", digits)
      if (length(digits) < 2) return 0
      return tolower(t) !~ /your|example|placeholder|change_?me|redacted|xxxx|dummy|fake|test|insert|replace/
    }
    function real_assignment(s,   n, i, parts) {
      if (!match(tolower(s), /(torbox|tmdb)[a-z0-9_]*(key|token)[^a-z0-9_=:,]*[=:,]/)) return 0
      n = split(substr(s, RSTART + RLENGTH), parts, /[^A-Za-z0-9_-]+/)
      for (i = 1; i <= n; i++) if (looks_real(parts[i])) return 1
      return 0
    }
    # Variable references and <placeholders> are dropped before looking.
    function real_value(v,   n, i, parts) {
      gsub(/\$\{?[A-Za-z_][A-Za-z0-9_]*|<[^>]*>|\{[^{}]*\}/, " ", v)
      n = split(v, parts, /[^A-Za-z0-9_-]+/)
      for (i = 1; i <= n; i++) if (looks_real(parts[i])) return 1
      return 0
    }
    function real_query(s,   v) {
      while (match(tolower(s), /[?&;](api_?key|(access_)?token)=/)) {
        s = substr(s, RSTART + RLENGTH); v = s
        sub(/[][:space:]"\047`&#)].*/, "", v)
        if (real_value(v)) return 1
      }
      return 0
    }
    # Sees TOML section headers and key lines in file order. The leading
    # punctuation covers indented, commented-out and quoted examples.
    function real_section_key(s,   q) {
      if (path != section_path) { section_path = path; in_provider = 0 }
      if (s ~ /^[^A-Za-z0-9[]*\[\[?[^][,]+\]\]?[[:space:]]*(#.*)?$/) {
        sub(/\].*/, "", s); in_provider = tolower(s) ~ /torbox|tmdb/
        return 0
      }
      if (!in_provider || !match(tolower(s), /^[^a-z0-9]*[a-z0-9_-]*(key|token)["\047]?[[:space:]]*=[[:space:]]*/)) return 0
      s = substr(s, RSTART + RLENGTH); q = substr(s, 1, 1)
      if (q == "\"" || q == "\047") { s = substr(s, 2); if (index(s, q)) s = substr(s, 1, index(s, q) - 1) }
      else sub(/[[:space:]#].*/, "", s)
      return real_value(s)
    }
    {
      tab = index($0, "\t"); path = substr($0, 3, tab - 3)
      rest = substr($0, tab + 1); colon = index(rest, ":")
      line = substr(rest, 1, colon - 1); content = substr(rest, colon + 1)
    }
    '"$filter"' { printf "%s:%s: %s\n", path, line, label }
  ' >>"$work/secrets"
}

scan_all_secrets() {
  : >"$work/secrets"
  scan_secret "Linear API key" 'lin_api_[A-Za-z0-9]+' &&
    scan_secret "Anthropic API key" 'sk-ant-[A-Za-z0-9_-]{16,}' &&
    scan_secret "OpenAI project key" 'sk-proj-[A-Za-z0-9_-]{16,}' &&
    scan_secret "GitHub token" 'gh[opsu]_[A-Za-z0-9]{20,}' &&
    scan_secret "Google API key" 'AIza[0-9A-Za-z_-]{30,}' &&
    scan_secret "private key" '-----BEGIN (RSA |EC |OPENSSH |DSA )?PRIVATE KEY-----' &&
    scan_secret "configured addon URL" \
      'https?://[^/[:space:]]+/([^[:space:]]*/)?[A-Za-z0-9_%=|.-]{32,}/([^[:space:]]*/)?manifest\.json' &&
    scan_secret "TorBox/TMDb credential" \
      '([Tt][Oo][Rr][Bb][Oo][Xx]|[Tt][Mm][Dd][Bb])[A-Za-z0-9_]*([Kk][Ee][Yy]|[Tt][Oo][Kk][Ee][Nn])' \
      'real_assignment(content)' &&
    scan_secret "credential in URL query" \
      '[?&;][A-Za-z_]*([Kk][Ee][Yy]|[Tt][Oo][Kk][Ee][Nn])=' \
      'real_query(content)' &&
    scan_secret "TorBox/TMDb section credential" \
      '^[^A-Za-z0-9[]*\[\[?[^][,]+\]\]?[[:space:]]*(#.*)?$|([Kk][Ee][Yy]|[Tt][Oo][Kk][Ee][Nn])[^=]*=' \
      'real_section_key(content)'
}

check_secrets() {
  local name="no hardcoded secrets"
  if [ ${#secret_files[@]} -eq 0 ]; then
    fail "$name (found no files to scan in $root)"
  elif ! scan_all_secrets; then
    fail "$name (scan error)"
  elif [ -s "$work/secrets" ]; then
    fail "$name"
    indent <"$work/secrets"
  else
    pass "$name (${#secret_files[@]} files)"
  fi
}

# --------------------------------------------------------- toolchain checks

run_step() {
  local name=$1
  shift
  printf '[ RUN] %s\n' "$name"
  if "$@"; then pass "$name"; else fail "$name (exit $?)"; fi
}

# Renders to a scratch file first, so a stale PNG can never pass as this run's.
render_headless() {
  local png="$work/render.png"
  blood build keeno.mac.main -o "$work/keeno-mac" || return
  "$work/keeno-mac" --headless-render "$png" --frames 3 || return
  if [ ! -s "$png" ]; then
    echo "keeno-mac exited 0 but wrote no PNG" >&2
    return 1
  fi
  if [ "$(head -c 8 "$png" | od -An -tx1 | tr -d ' \n')" != 89504e470d0a1a0a ]; then
    echo "keeno-mac output is not a PNG" >&2
    return 1
  fi
  mkdir -p -- "$(dirname -- "$headless")" && mv -f -- "$png" "$headless"
}

# --------------------------------------------------------------------- main

echo "== Static safety =="
if collect_files; then
  check_core_caps
  check_tls
  check_secrets
else
  fail "list repository files"
fi

if [ "$static_only" = 0 ]; then
  echo "== Blood toolchain =="
  if command -v blood >/dev/null 2>&1; then
    run_step "blood check" blood check
    run_step "blood test" blood test
    run_step "blood lint" blood lint
    if [ -n "$headless" ]; then
      run_step "headless render: $headless" render_headless
    fi
  else
    fail "blood not found on PATH or in $HOME/.blood/bin"
  fi
fi

if [ "$failures" -gt 0 ]; then
  echo "== GATE FAILED: $failures check(s) =="
  exit 1
fi
echo "== GATE PASSED =="
