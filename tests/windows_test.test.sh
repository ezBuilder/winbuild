#!/usr/bin/env bash
# winbuild test with a stand-in for GitHub: what is uploaded, what comes back as the result, and
# that nothing stays in the repository. The Windows side (lib/windows_test.ps1) needs Windows.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/wb-windows-test-test.XXXXXX")"
trap 'rm -rf "${TMP:?}"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
export WINBUILD_HOME="$TMP/home" WINBUILD_TEST_REPO=me/private G="$TMP/github"
mkdir -p "$G" "$TMP/bin"

cat > "$TMP/bin/gh" <<'GH'
#!/bin/bash
echo "$*" >> "$G/calls"
case "$1 $2" in
  "auth token") [ ! -f "$G/signed-out" ] ;;
  "api repos/me/private/actions/workflows/windows-test.yml") cat "$G/workflow" ;;
  "repo view") [ -n "$3" ] || exit 1; printf 'me/private\t%s\tdevelop\t%s\n' "$(cat "$G/private")" "$(cat "$G/permission")" ;;
  "release create") cp "$4" "$G/app.zip"; echo draft > "$G/release"; [ ! -f "$G/no-upload" ] ;;
  "release delete") if [ -f "$G/no-delete" ]; then /bin/sleep 1; exit 1; fi; rm "$G/release" ;;
  "workflow run") ;;
  "run list") echo 77 ;;
  "run view") cat "$G/status" ;;
  "run cancel") ;;
  "run download") [ -f "$G/result.json" ] && mkdir -p "$9" && cp "$G/result.json" "$9/" ;;
  "api repos/me/private/actions/runs/77/jobs") echo https://api/check/1 ;;
  "api https://api/check/1/annotations") cat "$G/annotation" ;;
  *) echo "unexpected: gh $*" >&2; exit 99 ;;
esac
GH
printf '#!/bin/sh\n' > "$TMP/bin/sleep"
chmod +x "$TMP/bin/gh" "$TMP/bin/sleep"
export PATH="$TMP/bin:$PATH"

pe() { # <file> <machine>: a header is enough here
  python3 - "$1" "$2" <<'PY'
import pathlib, struct, sys
p = pathlib.Path(sys.argv[1]); p.parent.mkdir(parents=True, exist_ok=True)
p.write_bytes(b"MZ" + bytes(58) + struct.pack("<I", 64) + b"PE\0\0" + struct.pack("<H", int(sys.argv[2], 16)) + bytes(64))
PY
}
pe "$TMP/앱 폴더/app.exe" AA64
touch "$TMP/앱 폴더/.DS_Store"
mkdir "$TMP/앱 폴더/data"
echo x > "$TMP/앱 폴더/data/한글.txt"
pe "$TMP/앱 폴더/createdump.exe" AA64 # part of every self-contained .NET program
pe "$TMP/앱 폴더/unins000.exe" 14C

run() { # <wanted exit code> <args...>
  local want="$1" rc=0
  shift
  : > "$G/calls"
  OUT="$("$ROOT/bin/winbuild" test "$@" --json)" || rc=$?
  [ "$rc" -eq "$want" ] || fail "exit code $rc instead of $want: $OUT"
  [ ! -f "$G/release" ] || fail "the draft release was left in the repository"
}
field() { python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(eval(sys.argv[2], {"d": d}))' "$OUT" "$1"; }

echo true > "$G/private"
echo active > "$G/workflow"
echo WRITE > "$G/permission"
echo completed > "$G/status"
echo '{"windows": "Windows 11", "machine": "Arm64", "installer": null, "warnings": ["app.exe: loaded C:\\x.dll"], "problems": [],
  "program": {"path": "app.exe", "running": true, "exitCode": null, "window": "My App", "seconds": 15.2}}' > "$G/result.json"
run 0 "$TMP/앱 폴더"
[ "$(field 'd["verified"], d["data"]["program"]["window"], d["warnings"]')" = "(False, 'My App', ['app.exe: loaded C:\\\\x.dll'])" ] || fail "result: $OUT"
grep -q -- '-f arch=arm64 -f start=app.exe -f run= ' "$G/calls" || fail "an arm64 build was sent to $(cat "$G/calls")"
[ "$(python3 -c 'import sys,zipfile; print(sorted(zipfile.ZipFile(sys.argv[1]).namelist()))' "$G/app.zip")" = "['app.exe', 'createdump.exe', 'data/한글.txt', 'unins000.exe']" ] || fail "wrong upload"
pe "$TMP/setup.exe" 14C
run 0 "$TMP/setup.exe" --seconds 5
grep -q -- '-f arch=x64 -f start=setup.exe -f run= -f seconds=5' "$G/calls" || fail "$(cat "$G/calls")"
run 0 "$TMP/setup.exe" --run app.exe
grep -q -- '-f start=setup.exe -f run=app.exe' "$G/calls" || fail "--run is for what the installer installed: $(cat "$G/calls")"

python3 - "$G/result.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1])); r["problems"] = [{"file": "app.exe", "message": "ended after 0.1 s with exit code -1073741515 = 0xC0000135 (a DLL is missing)"}]
json.dump(r, open(sys.argv[1], "w"))
PY
run 6 "$TMP/setup.exe"
[ "$(field 'd["diagnostics"][0]["code"], d["diagnostics"][0]["file"], len(d["artifacts"])')" = "('WB_WINDOWS_RUN', 'app.exe', 1)" ] || fail "a crash on Windows: $OUT"

rm "$G/result.json"
echo "The job was not started because recent account payments have failed or your spending limit needs to be increased." > "$G/annotation"
run 9 "$TMP/setup.exe"
[ "$(field 'd["error"]["code"], d["error"]["retryable"]')" = "('WB_ACCOUNT_BLOCKED', False)" ] || fail "billing: $OUT"
echo "The runner lost communication." > "$G/annotation"
run 7 "$TMP/setup.exe"

touch "$G/no-upload"
run 7 "$TMP/setup.exe"
rm "$G/no-upload"
echo false > "$G/private"
run 2 "$TMP/setup.exe"
! grep -q release "$G/calls" || fail "uploaded to a public repository"
run 2 "$TMP/setup.exe" --seconds many
echo true > "$G/private"
echo disabled_manually > "$G/workflow"
run 2 "$TMP/setup.exe"
! grep -q release "$G/calls" || fail "uploaded although the workflow cannot run"
echo active > "$G/workflow"
touch "$G/signed-out"
run 4 "$TMP/setup.exe"
[ "$(field 'd["error"]["next"]')" = "['gh auth login']" ] || fail "not signed in: $OUT"
rm "$G/signed-out"

# Nothing leaves this Mac unless it is clearly a finished build
nothing_sent() { [ ! -s "$G/calls" ] || fail "asked GitHub about $1: $(cat "$G/calls")"; }
pe "$TMP/project/target/release/app.exe" 8664
echo SECRET=1 > "$TMP/project/.env"
(cd "$TMP/project" && run 2 --arch x64 && nothing_sent "the current folder")
run 2 "$TMP/project" --arch x64
nothing_sent "a project folder with .env"
run 3 --arch x64 "$TMP/no-such-file"
nothing_sent "a path that does not exist"
run 6 "$TMP/앱 폴더/data" --arch x64
nothing_sent "a folder without programs"
pe "$TMP/앱 폴더/tool.exe" AA64
run 2 "$TMP/앱 폴더"
nothing_sent "a folder with two programs"
[ "$(field '"app.exe, tool.exe" in d["diagnostics"][0]["message"]')" = True ] || fail "does not name the choices: $OUT"
run 2 "$TMP/앱 폴더" --run missing.exe
nothing_sent "a program that is not there"
touch "$G/result.json"
echo '{"windows": "W", "machine": "Arm64", "installer": null, "warnings": [], "problems": [], "program": {"running": false, "exitCode": 0, "window": null, "seconds": 1}}' > "$G/result.json"
run 0 "$TMP/앱 폴더" --run tool.exe
grep -q -- '-f start=tool.exe -f run= ' "$G/calls" || fail "$(cat "$G/calls")"
rm "$TMP/앱 폴더/tool.exe"

# The program decides about the machine, not what lies next to it; --run may name a folder
pe "$TMP/앱 폴더/bin/elevate.exe" 14C
run 0 "$TMP/앱 폴더"
grep -q -- '-f arch=arm64 -f start=app.exe ' "$G/calls" || fail "a helper chose the machine: $(cat "$G/calls")"
pe "$TMP/two/x64/app.exe" 8664
pe "$TMP/two/arm64/app.exe" AA64
run 2 "$TMP/two" --run app.exe
[ "$(field '"arm64/app.exe, x64/app.exe" in d["diagnostics"][0]["message"]')" = True ] || fail "does not name the choices: $OUT"
run 0 "$TMP/two" --run 'arm64\app.exe'
grep -q -- '-f arch=arm64 -f start=arm64/app.exe ' "$G/calls" || fail "$(cat "$G/calls")"
touch -t 197001020000 "$TMP/two/x64/old.dat"
run 0 "$TMP/two" --run x64/app.exe

echo READ > "$G/permission"
run 2 "$TMP/setup.exe"
! grep -q release "$G/calls" || fail "uploaded to a repository it may not write to"
echo WRITE > "$G/permission"
: > "$G/calls"
rc=0
OUT="$(WINBUILD_TEST_REPO="" "$ROOT/bin/winbuild" test "$TMP/setup.exe" --json)" || rc=$?
[ "$rc" -eq 2 ] && [ ! -s "$G/calls" ] || fail "used GitHub although the user did not choose it: rc=$rc $(cat "$G/calls")"

# An interrupt while Windows works: nothing stays behind, in text mode as well
printf '#!/bin/sh\nexec /bin/sleep 0.2\n' > "$TMP/bin/sleep"
echo in_progress > "$G/status"
interrupt() { # <winbuild args...>
  : > "$G/calls"
  "$ROOT/bin/winbuild" test "$TMP/setup.exe" "$@" > "$TMP/out" 2>&1 &
  local pid=$!
  for _ in $(seq 100); do grep -q "run view" "$G/calls" && break; /bin/sleep 0.1; done
  kill -TERM "$pid"
  wait "$pid" || true
}
for mode in "" --json; do
  # shellcheck disable=SC2086
  interrupt $mode
  [ ! -f "$G/release" ] && grep -q "run cancel 77" "$G/calls" || fail "interrupted (${mode:-text}): the build or the run is still there: $(cat "$G/calls")"
done
touch "$G/no-delete"
interrupt --json
grep -q "could not delete the draft release" "$TMP/out" || fail "does not say that the build is still in the repository: $(cat "$TMP/out")"

echo "PASS: windows_test"
