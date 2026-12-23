#!/usr/bin/env bash
# Regression & smoke tests for lib/doctor.sh (wb_doctor) and lib/bootstrap.sh (wb_bootstrap).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

TMP_BASE="$(mktemp -d "${TMPDIR:-/tmp}/wb-doctor-test.XXXXXX")"
cleanup() { rm -rf "$TMP_BASE"; }
trap cleanup EXIT

# 1. Isolated empty WINBUILD_HOME must report MISSING and exit 1
EMPTY_OUT="$(
  WINBUILD_HOME="$TMP_BASE/empty-home" \
  WINBUILD_HOMEBREW="$TMP_BASE/empty-brew" \
  CARGO_HOME="$TMP_BASE/empty-cargo" \
  PATH="/usr/bin:/bin" \
  bash -c '
    set -u
    . "'"$ROOT"'/lib/env.sh"
    . "'"$ROOT"'/lib/doctor.sh"
    wb_doctor
  ' 2>&1 || printf '\n__RC=%d\n' "$?"
)"
grep -q '^__RC=1$' <<< "$EMPTY_OUT" \
  || { echo "FAIL: empty WINBUILD_HOME should exit 1:" >&2; printf '%s\n' "$EMPTY_OUT" >&2; exit 1; }
for comp in llvm winsysroot ucrt wine wineprefix rustup-targets xwin osslsigncode; do
  grep -Eq "^${comp}[[:space:]]+MISSING" <<< "$EMPTY_OUT" \
    || { echo "FAIL: expected $comp MISSING in empty env:" >&2; printf '%s\n' "$EMPTY_OUT" >&2; exit 1; }
done

# 2. Partial toolchain (missing llvm-mt and arm64 sysroot) must report exact missing details and exit 1
PARTIAL="$TMP_BASE/partial-home"
mkdir -p "$PARTIAL/llvm/bin" \
  "$PARTIAL/winsysroot/VC/Tools/MSVC/14.44.0/lib/x64" \
  "$PARTIAL/winsysroot/VC/Tools/MSVC/14.44.0/lib/x86" \
  "$PARTIAL/winsysroot/Windows Kits/10/Include/10.0.26100" \
  "$PARTIAL/winsysroot/Windows Kits/10/Lib/10.0.26100/um/x64" \
  "$PARTIAL/winsysroot/Windows Kits/10/Lib/10.0.26100/um/x86" \
  "$PARTIAL/winsysroot/Windows Kits/10/Lib/10.0.26100/ucrt/x64" \
  "$PARTIAL/winsysroot/Windows Kits/10/Lib/10.0.26100/ucrt/x86"
for t in clang-cl lld-link llvm-lib llvm-rc; do
  printf '#!/bin/sh\necho "clang version 23.1.5"\n' > "$PARTIAL/llvm/bin/$t"
  chmod +x "$PARTIAL/llvm/bin/$t"
done
touch "$PARTIAL/winsysroot/VC/Tools/MSVC/14.44.0/lib/x64/libcmt.lib" \
      "$PARTIAL/winsysroot/VC/Tools/MSVC/14.44.0/lib/x86/libcmt.lib" \
      "$PARTIAL/winsysroot/Windows Kits/10/Lib/10.0.26100/um/x64/kernel32.lib" \
      "$PARTIAL/winsysroot/Windows Kits/10/Lib/10.0.26100/um/x86/kernel32.lib" \
      "$PARTIAL/winsysroot/Windows Kits/10/Lib/10.0.26100/ucrt/x64/ucrt.lib" \
      "$PARTIAL/winsysroot/Windows Kits/10/Lib/10.0.26100/ucrt/x86/ucrt.lib"

PARTIAL_OUT="$(
  WINBUILD_HOME="$PARTIAL" \
  WINBUILD_HOMEBREW="$TMP_BASE/empty-brew" \
  CARGO_HOME="$TMP_BASE/empty-cargo" \
  PATH="/usr/bin:/bin" \
  bash -c '
    set -u
    . "'"$ROOT"'/lib/env.sh"
    . "'"$ROOT"'/lib/doctor.sh"
    wb_doctor
  ' 2>&1 || printf '\n__RC=%d\n' "$?"
)"
grep -q '^__RC=1$' <<< "$PARTIAL_OUT" \
  || { echo "FAIL: partial env should exit 1" >&2; exit 1; }
grep -Eq '^llvm[[:space:]]+MISSING.*llvm-mt' <<< "$PARTIAL_OUT" \
  || { echo "FAIL: partial llvm should name missing llvm-mt:" >&2; printf '%s\n' "$PARTIAL_OUT" >&2; exit 1; }
grep -Eq '^winsysroot[[:space:]]+MISSING.*arm64' <<< "$PARTIAL_OUT" \
  || { echo "FAIL: partial winsysroot should name missing arm64:" >&2; printf '%s\n' "$PARTIAL_OUT" >&2; exit 1; }

grep -Eq '^ucrt[[:space:]]+MISSING' <<< "$PARTIAL_OUT" \
  || { echo "FAIL: a sysroot without the pinned UCRT should be reported:" >&2; printf '%s\n' "$PARTIAL_OUT" >&2; exit 1; }

# 3. bootstrap into a temporary home. Every download is a local archive or a stub, so nothing is
# fetched and nobody's license is accepted.
fail() { echo "FAIL: $*" >&2; exit 1; }
REPO="$TMP_BASE/repo"
STUBS="$TMP_BASE/stubs"
mkdir -p "$REPO" "$STUBS/bin" "$TMP_BASE/wine/Wine Devel.app/Contents/Resources/wine/bin"
cp -R "$ROOT/bin" "$ROOT/lib" "$ROOT/toolchain" "$REPO/"
stub() { cat > "$1"; chmod +x "$1"; }
# shellcheck source=../lib/doctor.sh
. "$ROOT/lib/doctor.sh"
for t in "${WINBUILD_LLVM_FILES[@]}"; do # everything bootstrap unpacks must be in the archive
  t="${t/\[0-9\]\*/23}"
  mkdir -p "$TMP_BASE/llvm/pkg/$(dirname "${t/\*/23}")"
  printf '#!/bin/sh\necho "clang version 23.1.5"\n' | stub "$TMP_BASE/llvm/pkg/${t/\*/23}"
done
stub "$TMP_BASE/wine/Wine Devel.app/Contents/Resources/wine/bin/wine" <<'STUB'
#!/bin/sh
[ ! -e "$WINBUILD_HOME/wine-is-broken" ] && echo wine-11.23
STUB
stub "$TMP_BASE/wine/Wine Devel.app/Contents/Resources/wine/bin/wineboot" <<'STUB'
#!/bin/sh
touch "$WINEPREFIX/system.reg"
STUB
printf '#!/bin/sh\n' | stub "$TMP_BASE/wine/Wine Devel.app/Contents/Resources/wine/bin/wineserver"
tar -C "$TMP_BASE/llvm" -cJf "$TMP_BASE/llvm.tar.xz" pkg
tar -C "$TMP_BASE/wine" -cJf "$TMP_BASE/wine.tar.xz" "Wine Devel.app"
for t in osslsigncode cmake ninja cargo; do printf '#!/bin/sh\necho "%s 1.0"\n' "$t" | stub "$STUBS/bin/$t"; done
stub "$STUBS/bin/rustup" <<'STUB'
#!/bin/sh
printf '%s\n' x86_64-pc-windows-msvc i686-pc-windows-msvc aarch64-pc-windows-msvc
STUB
# Refuses what xwin 0.10 refuses: a value of the variable other than true or false, and no consent.
stub "$STUBS/bin/xwin" <<'STUB'
#!/bin/bash
[ "$1" != --version ] || { echo "xwin 0.10.0"; exit 0; }
case "${XWIN_ACCEPT_LICENSE-true}" in true|false) ;; *) echo "error: invalid value for --accept-license" >&2; exit 2 ;; esac
case " $* " in *" --accept-license "*) ;; *) echo "Error: license not accepted" >&2; exit 1 ;; esac
echo called >> "$WINBUILD_HOME/xwin-calls"
sdk="$WINBUILD_SYSROOT/Windows Kits/10"
mkdir -p "$sdk/Include/10.0.26100/ucrt"
for arch in x64 x86 arm64; do
  for dir in "$WINBUILD_SYSROOT/VC/Tools/MSVC/14.44.0/lib/$arch" "$sdk/Lib/10.0.26100/um/$arch" "$sdk/Lib/10.0.26100/ucrt/$arch"; do
    mkdir -p "$dir" && touch "$dir/x.lib"
  done
done
STUB
cat > "$REPO/lib/fetch_zip_members.py" <<'STUB'
import pathlib, sys
for name in ("include/corecrt_math.h", "lib/x64/ucrt.lib", "lib/x86/ucrt.lib", "lib/arm64/ucrt.lib"):
    path = pathlib.Path(sys.argv[2]) / name
    path.parent.mkdir(parents=True, exist_ok=True)
    path.touch()
STUB
# Usage: run <home> [env assignment or sandbox-exec prefix...] -- <winbuild args>; sets RC and OUT
run() {
  local home="$TMP_BASE/$1"
  local -a prefix=(env -u XWIN_ACCEPT_LICENSE)
  shift
  while [ "$1" != -- ]; do prefix+=("$1"); shift; done
  shift
  RC=0
  OUT="$(WINBUILD_HOME="$home" WINBUILD_HOMEBREW="$STUBS" CARGO_HOME="$STUBS" PATH="/usr/bin:/bin" \
    WINBUILD_LLVM_URL="file://$TMP_BASE/llvm.tar.xz" WINBUILD_LLVM_SHA256="$(shasum -a 256 "$TMP_BASE/llvm.tar.xz" | cut -d' ' -f1)" \
    WINBUILD_WINE_URL="file://$TMP_BASE/wine.tar.xz" WINBUILD_WINE_SHA256="$(shasum -a 256 "$TMP_BASE/wine.tar.xz" | cut -d' ' -f1)" \
    "${prefix[@]}" "$REPO/bin/winbuild" "$@" 2>&1)" || RC=$?
}
NO_ROSETTA='(version 1)(allow default)(deny file-read* (subpath "/Library/Apple/usr"))' # arch -x86_64 fails, as on macOS 28
NO_WINE='(version 1)(allow default)(deny mach-register)'

# 3a. Consent comes before every download, and only a clear yes counts.
run new -- bootstrap
[ "$RC" -eq 9 ] && [[ "$OUT" == *WB_CONSENT_REQUIRED* ]] || fail "bootstrap without consent: rc=$RC $OUT"
run new XWIN_ACCEPT_LICENSE=0 -- bootstrap
[ "$RC" -eq 9 ] || fail "XWIN_ACCEPT_LICENSE=0 taken as consent: rc=$RC $OUT"
[ ! -e "$TMP_BASE/new/toolchain" ] && [ ! -e "$TMP_BASE/new/xwin-calls" ] || fail "something was installed before the consent"
(
  export WINBUILD_HOME="$TMP_BASE/new" WINBUILD_ROOT="$REPO"
  unset XWIN_ACCEPT_LICENSE
  . "$REPO/lib/env.sh"
  . "$REPO/lib/bootstrap.sh"
  ! wb_bootstrap >/dev/null 2>&1 || fail "wb_bootstrap accepted the terms by itself"
  [ ! -e "$WINBUILD_HOME/toolchain" ] || fail "wb_bootstrap installed something before the consent"
)

# 3b. Where Wine cannot run, the rest is installed and doctor does not miss Wine.
for how in "$NO_ROSETTA|no Rosetta" "$NO_WINE|outside the sandbox"; do
  home="no-wine-${#how}"
  run "$home" sandbox-exec -p "${how%|*}" -- bootstrap --accept-license
  [ "$RC" -eq 0 ] || fail "bootstrap without Wine (${how#*|}): rc=$RC $OUT"
  [ "$(grep -c "^winbuild: warning: Wine was skipped: .*${how#*|}.*Inno Setup.*gen-snapshot" <<< "$OUT")" -eq 1 ] || fail "no clear warning (${how#*|}): $OUT"
  [ ! -e "$TMP_BASE/$home/wine" ] || fail "Wine was installed although it cannot run (${how#*|})"
  grep -q '^bootstrap: done$' <<< "$OUT" || fail "bootstrap stopped early: $OUT"
  run "$home" sandbox-exec -p "${how%|*}" -- doctor
  [ "$RC" -eq 0 ] || fail "doctor counts Wine as missing (${how#*|}): $OUT"
  grep -Eq '^wine +BLOCKED .*no Inno Setup, nor Flutter' <<< "$OUT" && grep -Eq '^llvm +OK' <<< "$OUT" || fail "doctor does not say what will not work: $OUT"
done

# When something else then fails, that is the reported cause, and the skipped Wine stays a warning.
json() { python3 -c 'import json, sys; d = json.loads(sys.argv[1]); print(eval(sys.argv[2]))' "$OUT" "$1"; }
CAUSE='"Wine was skipped" in str(d["warnings"]), "Wine" in str(d["diagnostics"]), d["error"]["code"]'
stop_without() { # <tool that is missing> <home>
  mv "$STUBS/bin/$1" "$STUBS/$1.away"
  run "$2" sandbox-exec -p "$NO_ROSETTA" -- bootstrap --accept-license --json
  mv "$STUBS/$1.away" "$STUBS/bin/$1"
  [ "$RC" -eq 4 ] && [ "$(json "$CAUSE")" = "(True, False, 'WB_TOOL_MISSING')" ] || fail "bootstrap without $1 blames Wine: rc=$RC $OUT"
}
stop_without osslsigncode "$home" # nor is there a brew to install it
[ "$(json '"brew not found under" in str(d["diagnostics"]), "bootstrap" in str(d["error"]["next"])')" = "(True, False)" ] || fail "missing brew: $OUT"
run "$home" -- logs --json
[ "$(json '"Wine was skipped" in str(d["warnings"]), "Wine" in str(d["diagnostics"])')" = "(True, False)" ] || fail "logs: $OUT"
mv "$STUBS/bin/rustup" "$STUBS/rustup.away"
run no-rustup -- bootstrap --accept-license --json
mv "$STUBS/rustup.away" "$STUBS/bin/rustup"
[ "$RC" -eq 4 ] && [ ! -e "$TMP_BASE/no-rustup/toolchain" ] || fail "a missing rustup must stop bootstrap before the downloads: rc=$RC $OUT"
[ "$(json '"rustup not found" in str(d["diagnostics"]), d["error"]["next"]')" = "(True, ['open https://rustup.rs'])" ] || fail "missing rustup: $OUT"
mv "$STUBS/bin/osslsigncode" "$STUBS/osslsigncode.away"
printf '#!/bin/sh\necho "Error: no bottle available" >&2\nexit 1\n' | stub "$STUBS/bin/brew"
run "$home" -- bootstrap --json
[ "$RC" -eq 5 ] && [ "$(json '"stopped at: osslsigncode" in str(d["diagnostics"])')" = True ] || fail "failing brew: rc=$RC $OUT"
rm "$STUBS/bin/brew"
mv "$STUBS/osslsigncode.away" "$STUBS/bin/osslsigncode"
rm -rf "$TMP_BASE/$home/wine" "$TMP_BASE/$home/wineprefix"

# 3c. Elsewhere Wine is still required, and the consent given above is remembered for repairs.
run "$home" -- doctor
[ "$RC" -eq 4 ] && grep -Eq '^wine +MISSING' <<< "$OUT" || fail "doctor should miss Wine where it can run: rc=$RC $OUT"
rm -rf "$TMP_BASE/$home/winsysroot"
run "$home" -- bootstrap
[ "$RC" -eq 0 ] && [ "$(wc -l < "$TMP_BASE/$home/xwin-calls")" -eq 2 ] || fail "a repair asked again: rc=$RC $OUT"
[ -f "$TMP_BASE/$home/wineprefix/system.reg" ] || fail "Wine was not set up: $OUT"
run "$home" -- doctor
[ "$RC" -eq 0 ] && grep -q '^doctor: all ok$' <<< "$OUT" || fail "doctor after bootstrap: rc=$RC $OUT"

# 3d. A complete toolchain asks nothing and does nothing, even when no consent is on record.
rm "$TMP_BASE/$home/ms-terms-accepted"
run "$home" -- bootstrap
[ "$RC" -eq 0 ] || fail "a complete toolchain needs consent: rc=$RC $OUT"
for comp in llvm xwin winsysroot ucrt wine wineprefix rustup-targets osslsigncode; do
  grep -q "^bootstrap: ${comp} ok (skip)$" <<< "$OUT" || fail "second bootstrap did not skip $comp: $OUT"
done
if grep -Eqi 'downloading|installing|splatting' <<< "$OUT"; then fail "second bootstrap performed work: $OUT"; fi
echo older > "$TMP_BASE/$home/winsysroot/.wb-ucrt"
run "$home" -- bootstrap
[ "$RC" -eq 9 ] || fail "the UCRT was downloaded without consent: rc=$RC $OUT"
run "$home" XWIN_ACCEPT_LICENSE=1 -- bootstrap
[ "$RC" -eq 0 ] || fail "XWIN_ACCEPT_LICENSE=1 is not taken as consent: rc=$RC $OUT"
rm -rf "$TMP_BASE/$home/winsysroot" # xwin itself refuses the 1
run "$home" XWIN_ACCEPT_LICENSE=1 -- bootstrap
[ "$RC" -eq 0 ] || fail "XWIN_ACCEPT_LICENSE=1 breaks xwin: rc=$RC $OUT"

# 3e. An installed Wine that does not start is installed again. If that does not help, the rest is
# still installed, and an Inno Setup build says what is wrong before it starts.
WINE="$TMP_BASE/$home/wine/Wine Devel.app/Contents/Resources/wine/bin/wine"
mkdir "$TMP_BASE/setup"
touch "$TMP_BASE/setup/a.iss"
printf '#!/bin/sh\nexit 1\n' > "$WINE"
run "$home" -- build "$TMP_BASE/setup"
[ "$RC" -eq 4 ] && [[ "$OUT" == *"does not start"*"winbuild bootstrap --json"* ]] || fail "build with a broken Wine: rc=$RC $OUT"
run "$home" -- bootstrap
[ "$RC" -eq 0 ] && [ "$("$WINE" --version)" = wine-11.23 ] || fail "the broken Wine was not repaired: rc=$RC $OUT"
rm "$TMP_BASE/$home/wineprefix/system.reg"
touch "$TMP_BASE/$home/wine-is-broken"
run "$home" -- bootstrap
[ "$RC" -eq 0 ] && grep -q '^winbuild: warning: Wine was skipped: it was just installed but does not start' <<< "$OUT" || fail "broken Wine: rc=$RC $OUT"
run "$home" -- doctor
[ "$RC" -eq 0 ] && grep -Eq '^wine +BLOCKED' <<< "$OUT" || fail "doctor with a broken Wine: rc=$RC $OUT"

# 4. wb_doctor on this Mac's own toolchain (read only; run `winbuild bootstrap` first)
# shellcheck source=../lib/env.sh
. "$ROOT/lib/env.sh"
# shellcheck source=../lib/doctor.sh
. "$ROOT/lib/doctor.sh"
DOC_OUT="$(wb_doctor)"
for comp in llvm winsysroot ucrt wine wineprefix rustup-targets xwin osslsigncode; do
  grep -Eq "^${comp}[[:space:]]+OK[[:space:]]" <<< "$DOC_OUT" \
    || { echo "FAIL: host wb_doctor did not report $comp OK:" >&2; printf '%s\n' "$DOC_OUT" >&2; exit 1; }
done
grep -q '^doctor: all ok$' <<< "$DOC_OUT" \
  || { echo "FAIL: host wb_doctor missing summary line:" >&2; printf '%s\n' "$DOC_OUT" >&2; exit 1; }

# 5. A sandbox that forbids Wine is reported, but does not count as a missing tool.
BLOCKED_OUT="$(sandbox-exec -p '(version 1)(allow default)(deny mach-register)' "$ROOT/bin/winbuild" doctor)" \
  || { echo "FAIL: doctor should succeed when only Wine is blocked: $BLOCKED_OUT" >&2; exit 1; }
if ! grep -Eq '^wine-sandbox +BLOCKED' <<< "$BLOCKED_OUT" || grep -q 'all ok' <<< "$BLOCKED_OUT"; then
  echo "FAIL: blocked Wine not reported: $BLOCKED_OUT" >&2
  exit 1
fi

echo "PASS: doctor.test.sh (empty + partial + consent + bootstrap with and without Wine + host doctor all ok)"
