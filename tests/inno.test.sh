#!/usr/bin/env bash
# Smoke & regression test for lib/inno.sh, lib/sign.sh, and lib/verify.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/env.sh
. "$ROOT/lib/env.sh"
# shellcheck source=../lib/inno.sh
. "$ROOT/lib/inno.sh"
# shellcheck source=../lib/sign.sh
. "$ROOT/lib/sign.sh"
# shellcheck source=../lib/verify.sh
. "$ROOT/lib/verify.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/wb-inno-test.XXXXXX")"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

STAGE="$TMP/stage"
OUT_DIR="$TMP/out"
mkdir -p "$STAGE/x64" "$STAGE/arm64" "$OUT_DIR"
printf 'dummy-x64-dll'   > "$STAGE/x64/app.dll"
printf 'dummy-arm64-dll' > "$STAGE/arm64/app.dll"

VER="0.0.1"
ISS="$TMP/app.iss"
SETUP_EXE="$OUT_DIR/App-Setup-${VER}.exe"
cat > "$ISS" <<'EOF'
[Setup]
AppName=App
AppVersion={#AppVersion}
DefaultDirName={autopf}\App
OutputBaseFilename=App-Setup-{#AppVersion}
[Files]
Source: "{#Stage}\x64\app.dll"; DestDir: "{app}\x64"
Source: "{#Stage}\arm64\app.dll"; DestDir: "{app}\arm64"
EOF

# 1. Compile a script that needs its /D defines (installs/caches Inno Setup 6 in a dedicated WINEPREFIX)
wb_inno "$ISS" "/DAppVersion=$VER" "/DStage=$STAGE" "/O$OUT_DIR"

[ -s "$SETUP_EXE" ] || { echo "FAIL: setup exe not generated: $SETUP_EXE" >&2; exit 1; }
ISCC_CACHED="$(wb_inno_iscc_path)" || { echo "FAIL: ISCC.exe not cached in $WINEPREFIX" >&2; exit 1; }
[ -f "$ISCC_CACHED" ] || { echo "FAIL: cached ISCC.exe missing: $ISCC_CACHED" >&2; exit 1; }

# 1b. Two compiles sharing the Wine prefix: the short one finishing must not abort the long
# one. A failed compile must leave neither a truncated installer nor temp files behind.
mkdir -p "$TMP/race/data"
head -c 16000000 /dev/urandom > "$TMP/race/data/big.bin"
head -c 200000 /dev/urandom > "$TMP/race/small.bin"
write_iss() { # <name> <source glob> [extra line]
  printf '[Setup]\nAppName=t\nAppVersion=1\nDefaultDirName={autopf}\\t\nOutputBaseFilename=%s\nCompression=lzma2/max\n[Files]\nSource: "%s"; DestDir: "{app}"\n%s\n' \
    "$1" "$(wb_winpath "$TMP/race")\\$2" "${3:-}" > "$TMP/$1.iss"
}
write_iss long 'data\*'
write_iss short 'small.bin'
write_iss broken 'data\*' '[Files]
Source: "Z:\does-not-exist.bin"; DestDir: "{app}"'
wb_inno "$TMP/short.iss" /Qp "/O$TMP/race-short" >"$TMP/short.log" 2>&1 & SHORT_PID=$!
wb_inno "$TMP/long.iss" /Qp "/O$TMP/race-long" >"$TMP/long.log" 2>&1 & LONG_PID=$!
wait "$SHORT_PID" || { echo "FAIL: short compile failed" >&2; cat "$TMP/short.log" >&2; exit 1; }
wait "$LONG_PID" || { echo "FAIL: concurrent compile was aborted" >&2; cat "$TMP/long.log" >&2; exit 1; }
[ "$(stat -f%z "$TMP/race-long/long.exe")" -gt 16000000 ] || { echo "FAIL: long installer is truncated" >&2; exit 1; }
if wb_inno "$TMP/broken.iss" /Qp "/O$TMP/race-broken" >/dev/null 2>&1; then
  echo "FAIL: broken script should fail" >&2
  exit 1
fi
[ -z "$(ls -A "$TMP/race-broken")" ] || { echo "FAIL: failed compile left files: $(ls -A "$TMP/race-broken")" >&2; exit 1; }

# 2. wb_verify detects generated setup exe as PE with machine, subsystem, imports, signature
VERIFY_OUT="$(wb_verify "$SETUP_EXE")"
grep -qE 'format: +PE32' <<< "$VERIFY_OUT" \
  || { echo "FAIL: wb_verify did not report PE32/PE32+: $VERIFY_OUT" >&2; exit 1; }
grep -q 'machine:' <<< "$VERIFY_OUT" \
  || { echo "FAIL: wb_verify missing machine: $VERIFY_OUT" >&2; exit 1; }
grep -q 'subsystem:' <<< "$VERIFY_OUT" \
  || { echo "FAIL: wb_verify missing subsystem: $VERIFY_OUT" >&2; exit 1; }
grep -q 'imports:' <<< "$VERIFY_OUT" \
  || { echo "FAIL: wb_verify missing imports: $VERIFY_OUT" >&2; exit 1; }
grep -q 'signature: unsigned' <<< "$VERIFY_OUT" \
  || { echo "FAIL: wb_verify expected unsigned: $VERIFY_OUT" >&2; exit 1; }

# 3. wb_verify rejects non-PE file
NOT_PE="$TMP/not-a-pe.txt"
printf 'hello world\n' > "$NOT_PE"
if wb_verify "$NOT_PE" >/dev/null 2>&1; then
  echo "FAIL: wb_verify should reject non-PE file" >&2
  exit 1
fi

# 4. wb_sign skips gracefully with explicit message when WINBUILD_SIGN_CERT is unset
SKIP_OUT="$(unset WINBUILD_SIGN_CERT WINBUILD_SIGN_PASS WINBUILD_SIGN_REQUIRED; wb_sign "$SETUP_EXE")"
grep -qi 'skip' <<< "$SKIP_OUT" \
  || { echo "FAIL: wb_sign did not emit skip message: $SKIP_OUT" >&2; exit 1; }

# 5. wb_sign rejects CLI credential flags (env-only policy)
if wb_sign -pkcs12 "$TMP/fake.pfx" "$SETUP_EXE" >/dev/null 2>&1; then
  echo "FAIL: wb_sign should reject CLI flags" >&2
  exit 1
fi

# 6. wb_sign signs PE with temporary self-signed PKCS#12 cert via env vars, and wb_verify detects signature
SIGNED_EXE="$TMP/App-Setup-signed.exe"
cp "$SETUP_EXE" "$SIGNED_EXE"
TEST_PASS="wb-test-pass-123"
openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$TMP/test.key" -out "$TMP/test.crt" \
  -days 1 -subj "/CN=WinBuild Test" >/dev/null 2>&1
openssl pkcs12 -export \
  -inkey "$TMP/test.key" -in "$TMP/test.crt" \
  -out "$TMP/test.pfx" -passout "pass:$TEST_PASS" >/dev/null 2>&1

WINBUILD_SIGN_CERT="$TMP/test.pfx" WINBUILD_SIGN_PASS="$TEST_PASS" wb_sign "$SIGNED_EXE" >/dev/null
SIGNED_VERIFY="$(wb_verify "$SIGNED_EXE")"
grep -q 'signature: signed' <<< "$SIGNED_VERIFY" \
  || { echo "FAIL: wb_verify did not detect signature after wb_sign: $SIGNED_VERIFY" >&2; exit 1; }

# 7. The default Inno Setup package must match its pinned checksum; an overridden one has none.
mkdir -p "$TMP/pkg/tools"
echo ISCC > "$TMP/pkg/tools/ISCC.exe"
(cd "$TMP/pkg" && zip -qr "$TMP/fake.nupkg" tools)
FAKE_SHA="$(shasum -a 256 "$TMP/fake.nupkg" | cut -d' ' -f1)"
(
  export WINBUILD_HOME="$TMP/home" WINEPREFIX="$TMP/home/wineprefix"
  PKG="$WINBUILD_HOME/dl/tools.innosetup.$WINBUILD_INNO_VERSION.nupkg"
  CALLS="$TMP/curl-calls"
  curl() { # stands in for nuget.org
    while [ "$1" != -o ]; do shift; done
    echo "$3" >> "$CALLS"
    cp "$TMP/fake.nupkg" "$2"
  }
  fails() { echo "FAIL: $*" >&2; exit 1; }
  install() { rm -rf "$WINEPREFIX"; ERR="$(wb_inno_ensure 2>&1)"; }

  if install; then fails "a package with the wrong checksum was installed"; fi
  [[ "$ERR" == *"failed to download"*"wrong checksum"* ]] || fails "wrong checksum reported as: $ERR"
  [ -z "$(ls -A "$WINBUILD_HOME/dl")" ] || fails "the wrong package was kept"
  cp "$TMP/fake.nupkg" "$PKG"
  if install; then fails "a wrong package from an earlier run was installed"; fi
  [ "$(wc -l < "$CALLS")" -eq 2 ] || fails "a wrong package from an earlier run was not downloaded again"

  PINNED="$WINBUILD_INNO_PINNED"
  [ "${PINNED% *}" = "$WINBUILD_INNO_VERSION" ] || fails "the default version has no checksum"
  WINBUILD_INNO_PINNED="$WINBUILD_INNO_VERSION $FAKE_SHA"
  install && [[ "$ERR" != *warning* ]] || fails "the pinned package was refused or warned about: $ERR"
  WINBUILD_INNO_PINNED="$PINNED"
  WINBUILD_INNO_URL=https://example.invalid/x.nupkg install && [[ "$ERR" == *"warning: Inno Setup $WINBUILD_INNO_VERSION from https://example.invalid/x.nupkg"*"without a checksum"* ]] \
    || fails "an overridden address does not say that it is unchecked: $ERR"
  WINBUILD_INNO_VERSION=6.0.0 install && [[ "$ERR" == *"warning: Inno Setup 6.0.0"* ]] || fails "an overridden version does not say that it is unchecked: $ERR"
)

echo "PASS: inno.test.sh (script with defines -> PE setup exe + wb_verify + wb_sign skip & sign + package checksum)"
