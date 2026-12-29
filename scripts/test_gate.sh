#!/usr/bin/env bash
#
# Self-tests for scripts/gate.sh. Every fixture lives in a temporary directory
# and is checked through --root, so the real repository is never touched.

set -euo pipefail

gate="$(cd -- "$(dirname "$0")" && pwd -P)/gate.sh"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/keeno-gate-test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
# A git hook exports these; they would point fixtures at the real repository.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

passed=0
failed=0
count=0

ok() {
  printf 'ok   - %s\n' "$1"
  passed=$((passed + 1))
}
not_ok() {
  printf 'FAIL - %s: %s\n' "$1" "$2"
  sed 's/^/       | /' "$tmp/out"
  failed=$((failed + 1))
}

# Starts a clean fixture and sets $repo.
fixture() {
  count=$((count + 1))
  repo="$tmp/repo$count"
  mkdir -p "$repo/pkg/core" "$repo/pkg/net"
  cat >"$repo/pkg/core/package.blood" <<'EOF'
Package {
    name: "keeno.core"
    caps: []
}
EOF
  cat >"$repo/pkg/net/package.blood" <<'EOF'
Package {
    name: "keeno.net"
    deps: [Dep { name: "http", source: .Blood, caps: [.Net] }]
}
EOF
  printf 'namespace keeno.net\n\npub fn port() -> u16 { 8080 }\n' >"$repo/pkg/net/net.blood"
}

write() { # write PATH TEXT
  mkdir -p "$(dirname "$repo/$1")"
  printf '%s\n' "$2" >"$repo/$1"
}

# expect NAME STATUS PATTERN [GATE_ARGS...]: exact exit status, and output that
# contains PATTERN, so a case cannot pass by failing for the wrong reason.
expect() {
  local name=$1 want=$2 pattern=$3 rc=0
  shift 3
  [ $# -gt 0 ] || set -- --static-only
  "$BASH" "$gate" "$@" --root "$repo" >"$tmp/out" 2>&1 || rc=$?
  if [ "$rc" -ne "$want" ]; then
    not_ok "$name" "exit $rc, wanted $want"
  elif ! grep -qF -e "$pattern" "$tmp/out"; then
    not_ok "$name" "output lacks: $pattern"
  else
    ok "$name"
  fi
}

echo "# clean"
fixture
expect "clean repo passes" 0 "GATE PASSED"
fixture; rm "$repo"/pkg/*/*.blood; write README.md "Keeno"
expect "repo without packages passes" 0 "[SKIP] pure core"

echo "# pure core"
core=pkg/core/package.blood
fixture; write $core 'Package { name: "keeno.core" }'
expect "missing caps fails" 1 "$core:1: Package has no caps"
fixture; write $core $'Package {\n    name: "keeno.core"\n    caps: [.Net]\n}'
expect "non-empty caps fails with its line" 1 "$core:3: caps must be"
fixture; write $core $'Package {\n    name: "keeno.core"\n    // caps: []\n}'
expect "commented-out caps fails" 1 "Package has no caps"
fixture; write $core 'Package { name: "keeno.core", test_caps: [], deps: [Dep { name: "color", caps: [] }] }'
expect "caps on a Dep or test_caps does not count" 1 "Package has no caps"
fixture; write $core $'Package {\n    name: "keeno.core" // caps: [.Net]\n    caps :\t[\n    ] // pure\n}'
expect "odd whitespace and comments pass" 0 "[PASS] pure core"

echo "# TLS ban"
net=pkg/net/package.blood
for dep in tls tls.io http.tls; do
  fixture; write $net $'Package {\n    name: "keeno.net"\n    deps: [Dep { name: "'$dep$'", source: .Blood }]\n}'
  expect "manifest dep on $dep fails" 1 "$net:3:"
done
fixture; write pkg/net/a.blood $'namespace keeno.net\npub fn f() { http.tls.connect() }'
expect "code using http.tls. fails" 1 "pkg/net/a.blood:2:"
fixture; write pkg/net/a.blood $'namespace keeno.net\npub fn f(c: tls.Config) {}'
expect "code using tls. fails" 1 "pkg/net/a.blood:2:"
fixture; write pkg/net/a.blood 'let s = "${tls.io.version()}"'
expect "tls inside string interpolation fails" 1 "pkg/net/a.blood:1:"
fixture; write pkg/net/a.blood $'let q = \'"\'; let c = tls.connect()'
expect "a quote character literal does not hide tls" 1 "pkg/net/a.blood:1:"
fixture; write pkg/net/a.blood $'let details = film.details.len()\nlet n = utils.count(details)\nlet m = subtls.x + state.tls.on'
expect "details and utils pass" 0 "[PASS] no unaudited TLS"
fixture; write pkg/net/a.blood $'// never use http.tls.connect\nlet u = "https://tls.example.com/http.tls.md"'
expect "tls in comments and string text passes" 0 "[PASS] no unaudited TLS"
fixture; write $net $'Package {\n    name: "keeno.net"\n    grants: [Grant { via: ["http", "tls"], caps: [.Fs] }]\n}'
expect "the Grant that plain http requires passes" 0 "[PASS] no unaudited TLS"
fixture; write pkg/net/a.blood 'let v = tls.version() // gate:allow-tls'
expect "gate:allow-tls comment passes" 0 "[PASS] no unaudited TLS"
fixture; write pkg/net/a.blood 'let v = tls.version("gate:allow-tls")'
expect "gate:allow-tls in a string does not count" 1 "pkg/net/a.blood:1:"

echo "# secrets"
# Assembled at runtime so no secret scanner mistakes this file for a leak.
body=aB3dE5gH7jK9mN1pQ3sT5vW7yZ9bC1dF3
uuid=3f2b8c1e-9a4d-4e7f-8b6a-1c5d9e0f7a23
secret_case() { # secret_case NAME LABEL TEXT
  fixture; write docs/notes.md $'intro\n'"$3"
  expect "$1 fails" 1 "docs/notes.md:2: $2"
  if grep -qF -e "$3" "$tmp/out"; then not_ok "$1 is redacted" "the secret was printed"; fi
}
secret_case "lin_api_ token" "Linear API key" "lin_api_TEST1234567890"
secret_case "sk-ant- key" "Anthropic API key" "sk-ant-$body"
secret_case "sk-proj- key" "OpenAI project key" "sk-proj-$body"
secret_case "GitHub token" "GitHub token" "ghp_$body"
secret_case "Google API key" "Google API key" "AIza$body"
secret_case "private key" "private key" "-----BEGIN OPENSSH ""PRIVATE KEY-----"
secret_case "TORBOX_API_KEY uuid" "TorBox/TMDb credential" "TORBOX_API_KEY=$uuid"
secret_case "TMDB_API_KEY hex" "TorBox/TMDb credential" "\"TMDB_API_KEY\": \"${uuid//-/}\""
secret_case "typed Blood constant" "TorBox/TMDb credential" "pub const TMDB_API_KEY: str = \"$body\""
secret_case "configured addon URL" "configured addon URL" "https://addon.test/stremio/$uuid/manifest.json"
fixture; write docs/setup.md 'TORBOX_API_KEY=your_torbox_api_key_goes_here_123
TMDB_API_KEY=<your key>
TMDB_API_KEY="00000000-0000-0000-0000-000000000000"
export TORBOX_API_KEY="${TORBOX_API_KEY:-}"
let k = std.sys.Env.var("TORBOX_API_KEY")
https://v3-cinemeta.strem.io/manifest.json'
expect "placeholders and env lookups pass" 0 "[PASS] no hardcoded secrets"
fixture
for f in package.lock scripts/test_gate.sh design/assets/a.txt; do write "$f" "lin_api_TEST1234567890"; done
printf 'lin_api_TEST1234567890\0\1' >"$repo/blob.bin"
expect "excluded and binary files pass" 0 "[PASS] no hardcoded secrets"

echo "# git file selection"
fixture; git -C "$repo" init -q
write .gitignore ".env"; write .env "lin_api_TEST1234567890"
expect "ignored file is not scanned" 0 "GATE PASSED"
git -C "$repo" add -f .env
expect "ignored but tracked file is scanned" 1 ".env:1: Linear"
fixture; git -C "$repo" init -q
write "new file.md" "lin_api_TEST1234567890"
expect "untracked file is scanned" 1 "new file.md:1: Linear"

echo "# toolchain steps (stub blood)"
mkdir "$tmp/bin"
cat >"$tmp/bin/blood" <<'EOF'
#!/usr/bin/env bash
[ "$1" != "${STUB_FAIL:-}" ] || exit 3
if [ "$1" = build ]; then
  [ "$2" = keeno.mac.main ] && [ "$3" = -o ] || exit 9
  cp "$STUB_APP" "$4"
fi
EOF
cat >"$tmp/app" <<'EOF'
#!/usr/bin/env bash
[ "$1" = --headless-render ] && [ "$3" = --frames ] && [ "${4:-0}" -ge 1 ] || exit 9
printf "${STUB_PNG-\211PNG\r\n\032\npixels}" >"$2"
EOF
chmod +x "$tmp/bin/blood" "$tmp/app"
export PATH="$tmp/bin:$PATH" STUB_APP="$tmp/app"
fixture
expect "all toolchain steps pass" 0 "[PASS] blood lint" --root "$repo"
for step in check test lint; do
  STUB_FAIL=$step expect "failing blood $step fails the gate" 1 "[FAIL] blood $step (exit 3)" --root "$repo"
done
STUB_FAIL=check expect "--static-only skips the toolchain" 0 "GATE PASSED"
expect "headless render passes" 0 "[PASS] headless render" --headless "$tmp/shots/home.png"
if [ -s "$tmp/shots/home.png" ]; then ok "headless PNG is written"; else not_ok "headless PNG is written" "missing"; fi
STUB_PNG="" expect "empty PNG fails despite a stale one" 1 "wrote no PNG" --headless "$tmp/shots/home.png"
STUB_PNG="oops" expect "non-PNG output fails" 1 "not a PNG" --headless "$tmp/shots/home.png"
STUB_FAIL=build expect "failed mac build fails" 1 "[FAIL] headless render" --headless "$tmp/shots/home.png"

echo "# usage"
expect "unknown flag is a usage error" 2 "unknown argument" --nope
expect "--headless with --static-only is a usage error" 2 "cannot be combined" --static-only --headless x.png

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
