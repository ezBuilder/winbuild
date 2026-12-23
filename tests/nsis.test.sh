#!/usr/bin/env bash
# NSIS stack with the real makensis: `winbuild build` on a Korean MUI2 installer in a folder with
# spaces, output names, failures, and the low-level command. Needs no Wine. Builds use a
# temporary WINBUILD_HOME; only the Windows SDK of the real one is read, by the gate.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SYSROOT="${WINBUILD_HOME:-$HOME/.winbuild}/winsysroot"
TMP="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/wb-nsis-test.XXXXXX")" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
[ -d "$SYSROOT" ] || fail "no sysroot at $SYSROOT (run: winbuild bootstrap)"

export WINBUILD_HOME="$TMP/home"
mkdir -p "$WINBUILD_HOME"
ln -s "$SYSROOT" "$WINBUILD_HOME/winsysroot"
unset LANG LC_ALL LC_CTYPE NSISDIR # what an agent's shell may look like
WB="$ROOT/bin/winbuild"

field() { python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(eval(sys.argv[2], {"d": d}))' "$OUT" "$1"; }
run() { # <exit code> <winbuild args...>: keeps $OUT
  local want="$1" rc=0
  shift
  OUT="$("$WB" "$@" 2>"$TMP/stderr")" || rc=$?
  [ "$rc" -eq "$want" ] || fail "winbuild $*: exit $rc, expected $want: $OUT $(cat "$TMP/stderr")"
}

P="$TMP/설치 프로그램"
mkdir -p "$P/payload files" "$P/elsewhere"
printf 'hello' > "$P/payload files/a.txt"
# OutFile: a !define, a Windows-style relative folder, and a name with spaces and Korean.
cat > "$P/setup.nsi" <<'NSI'
Unicode true
!ifndef VERSION
!define VERSION "0"
!endif
!define APP "한글 앱"
!include "MUI2.nsh"
Name "${APP}"
OutFile "elsewhere\${APP} 설치 ${VERSION}.exe"
InstallDir "$LOCALAPPDATA\wbtest"
RequestExecutionLevel user
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "Korean"
Section
  SetOutPath "$INSTDIR"
  File "payload files\a.txt"
  File /r "payload files\*.*"
  WriteUninstaller "$INSTDIR\uninstall.exe"
SectionEnd
Section "Uninstall"
  Delete "$INSTDIR\a.txt"
  Delete "$INSTDIR\uninstall.exe"
  RMDir "$INSTDIR"
SectionEnd
NSI

# 1. build: verified, in --out, named after OutFile, with Windows- and Mac-style defines; nothing
# is written where OutFile points.
cd /
run 0 build "$P" --out "$TMP/out dir" --json -- /DVERSION=1.2
[ "$(field 'd["verified"]')" = True ] || fail "not verified: $OUT"
exe="$TMP/out dir/한글 앱 설치 1.2.exe"
[ -s "$exe" ] || fail "no installer named after OutFile: $OUT $(ls -R "$TMP/out dir")"
[ "$(field '[a["path"] for a in d["artifacts"]][1]')" = "$exe" ] || fail "artifact not reported: $OUT"
[ -z "$(ls -A "$P/elsewhere")" ] || fail "OutFile was not overridden: $(ls "$P/elsewhere")"
run 0 build "$P/setup.nsi" --out "$TMP/out dir" --json -- -DVERSION=2.0
[ -s "$TMP/out dir/한글 앱 설치 2.0.exe" ] || fail "-D not applied: $OUT"

# 2. An OutFile after the sections, and a commented-out one, do not decide the location; a script
# without OutFile is named after itself.
mkdir "$TMP/late" "$TMP/plain"
printf 'Name x\nSection\nSectionEnd\nOutFile "%s/late/real.exe"\n/*\nOutFile commented.exe\n*/\n' "$TMP" > "$TMP/late/s.nsi"
run 0 build "$TMP/late" --out "$TMP/out-late" --json
[ -s "$TMP/out-late/real.exe" ] && [ ! -e "$TMP/late/real.exe" ] || fail "late OutFile: $OUT $(ls "$TMP/out-late" "$TMP/late")"
printf 'Name x\nSection\nSectionEnd\n' > "$TMP/plain/tool.nsi"
run 0 build "$TMP/plain" --out "$TMP/out-plain" --json
[ -s "$TMP/out-plain/tool.exe" ] || fail "script without OutFile: $OUT"

# 3. Warnings are reported and do not fail the build.
printf 'Name x\nOutFile w.exe\n!warning "check me"\nVar unused\nSection\nSectionEnd\n' > "$TMP/plain/tool.nsi"
run 0 build "$TMP/plain" --out "$TMP/out-warn" --json
[[ "$(field 'd["warnings"]')" == *"check me"*"6001"* ]] || fail "warnings not reported: $OUT"

# 4. Script errors: located, in included files too; no output is published or left behind.
mkdir "$TMP/bad"
printf 'OutFile b.exe\nName x\nSection\n  File "no\\such.txt"\nSectionEnd\n' > "$TMP/bad/b.nsi"
run 5 build "$TMP/bad" --out "$TMP/out-bad" --json
[ "$(field 'd["error"]["code"]')" = WB_BUILD_FAILED ] || fail "code: $OUT"
[ "$(field 'd["diagnostics"][0]["file"].endswith("bad/b.nsi"), d["diagnostics"][0]["line"], "no files found" in d["diagnostics"][0]["message"]')" = "(True, 4, True)" ] \
  || fail "diagnostics: $OUT"
[ ! -e "$TMP/out-bad/b.exe" ] && [ -z "$(ls "$TMP/bad" | grep -v '^b.nsi$')" ] || fail "failed build left output"
printf '!include "part.nsh"\nOutFile b.exe\nSection\nSectionEnd\n' > "$TMP/bad/b.nsi"
printf 'Name x\nBogusCommand 1\n' > "$TMP/bad/part.nsh"
run 5 build "$TMP/bad" --json
[ "$(field 'd["diagnostics"][0]["file"].endswith("bad/part.nsh"), d["diagnostics"][0]["line"], d["diagnostics"][0]["message"]')" = "(True, 2, 'Invalid command: \"BogusCommand\"')" ] \
  || fail "included file diagnostics: $OUT"
run 2 build "$TMP/bad" --json -- "/O$TMP/elsewhere"
run 2 build "$TMP/bad" --json -- "-O$TMP/compiler.log"
run 2 nsis "$TMP/bad/b.nsi" stray.nsi --json
run 2 nsis "$TMP/bad/b.nsi" "/O$TMP/elsewhere" "-O$TMP/compiler.log" --json

# 5. The low-level command: without /O the script's OutFile decides, with /O the folder is ours.
run 0 nsis "$P/setup.nsi" /DVERSION=3 --json
[ -s "$P/elsewhere/한글 앱 설치 3.exe" ] || fail "nsis without /O: $OUT"
cd "$TMP"
run 0 nsis "설치 프로그램/setup.nsi" /DVERSION=4 '/Oout ${NSISDIR} $x' --json
[ -s "$TMP/out \${NSISDIR} \$x/한글 앱 설치 4.exe" ] || fail "nsis with /O: $OUT"
[ "$(field 'd["artifacts"][0]["path"].endswith("설치 4.exe")')" = True ] || fail "artifact: $OUT"

# 6. The name and the content come from one run: a build counter cannot make them disagree.
C="$TMP/counter"
mkdir "$C"
echo 5 > "$C/n"
cat > "$C/c.nsi" <<'NSI'
!system 'n=$(($(cat n)+1)); echo $n > n; echo "!define BUILD $n" > build.nsh'
!include build.nsh
Name x
OutFile /* c */ "app-${BUILD}.exe"
!finalize 'echo ${BUILD} > built "%1"'
Section
SectionEnd
NSI
run 0 build "$C" --out "$TMP/out-counter" --json
[ -s "$TMP/out-counter/app-$(cat "$C/built" | cut -d' ' -f1).exe" ] && [ "$(cat "$C/n")" = 6 ] \
  || fail "name and content differ: $(ls "$TMP/out-counter") built=$(cat "$C/built") n=$(cat "$C/n")"
# A script that silences makensis hides the compiled name: a stable one is still found, around
# comments; one that changes every run is refused instead of guessed.
printf '!verbose 2\nName x\n/* a\n b */ OutFile /* c */ "quiet.exe"\nSection\nSectionEnd\n' > "$TMP/plain/tool.nsi"
run 0 build "$TMP/plain" --out "$TMP/out-quiet" --json
[ -s "$TMP/out-quiet/quiet.exe" ] || fail "silenced script: $OUT $(ls "$TMP/out-quiet")"
printf '!verbose push\n!verbose 2\nOutFile "hidden.exe"\n!verbose pop\nName x\nSection\nSectionEnd\n' > "$TMP/plain/tool.nsi"
run 0 build "$TMP/plain" --out "$TMP/out-hidden" --json
[ -s "$TMP/out-hidden/hidden.exe" ] || fail "hidden OutFile: $OUT $(ls "$TMP/out-hidden")"
sed -i '' 's/^Name x$/!verbose 2\nName x/' "$C/c.nsi"
run 5 build "$C" --out "$TMP/out-silent" --json
[ -z "$(ls -A "$TMP/out-silent" 2>/dev/null)" ] && [[ "$(field 'd["diagnostics"]')" == *"changes on every"* ]] \
  || fail "changing name published: $OUT $(ls "$TMP/out-silent")"

# 7. A failed build logs no expanded script, so /D secrets stay out of it.
printf 'Name x\nOutFile x.exe\n!finalize "true ${PW} %%1"\n!include "nope.nsh"\nSection\nSectionEnd\n' > "$TMP/bad/b.nsi"
run 5 build "$TMP/bad" --json -- /DPW=s3cret-value
! grep -q s3cret "$(field 'd["logDir"]')/output.log" || fail "secret in the log"
printf 'Name x\nOutFile x.exe\n!finalize "true ${PW} %%1"\nSection\nSectionEnd\n' > "$TMP/bad/b.nsi"
run 0 build "$TMP/bad" --out "$TMP/out-secret" --json -- /DPW=s3cret-value
! grep -q s3cret "$(field 'd["logDir"]')/output.log" || fail "secret in the log of a good build"

# 8. Errors without a line number are diagnostics; an unclosed block is named as such.
diag() { # <script text> <words expected in the first diagnostic>
  printf '%b' "$1" > "$TMP/bad/b.nsi"
  run 5 build "$TMP/bad" --json
  [[ "$(field 'd["diagnostics"][0]["message"]')" == *"$2"* ]] || fail "expected '$2': $OUT"
}
diag 'Name x\nOutFile x.exe\nSection\nCall Nope\nSectionEnd\n' 'resolving install function "Nope"'
diag 'Name x\nOutFile x.exe\nSection\nGoto nolabel\nSectionEnd\n' 'could not resolve label "nolabel"'
diag 'Name x\nOutFile x.exe\n' 'no sections'
diag 'Name x\nOutFile x.exe\nSection\nDetailPrint a\n' 'Section is not closed'
diag 'Name x\nOutFile x.exe\nFunction a\n' 'Function is not closed'

# 9. An interrupted build leaves nothing in TMPDIR.
mkdir "$TMP/slow" "$TMP/tmpdir"
printf '!system "touch started; sleep 20"\nName x\nOutFile x.exe\nSection\nSectionEnd\n' > "$TMP/slow/s.nsi"
TMPDIR="$TMP/tmpdir" "$WB" build "$TMP/slow" --json > "$TMP/interrupted" 2>/dev/null &
job=$!
for _ in $(seq 100); do [ -e "$TMP/slow/started" ] && break; sleep 0.1; done
[ -e "$TMP/slow/started" ] || fail "the build did not start"
kill -TERM "$job"
wait "$job" && fail "interrupted build succeeded"
# The result is printed while the job may still be removing its folder; give it a moment.
for _ in $(seq 50); do [ -n "$(find "$TMP/tmpdir" -name 'wb-nsis.*')" ] || break; sleep 0.1; done
[ -z "$(find "$TMP/tmpdir" -name 'wb-nsis.*')" ] || fail "work folder left after interrupt"

# 10. doctor reports the compiler.
"$WB" doctor > "$TMP/doctor" || true
grep -Eq '^makensis +OK +3\.' "$TMP/doctor" || fail "doctor: $(cat "$TMP/doctor")"

echo "PASS: nsis.test.sh"
