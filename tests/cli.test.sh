#!/usr/bin/env bash
# bin/winbuild contract: every listed command is wired, each failure maps to its exit code, and
# --json prints exactly one schema-valid object. Build modules are replaced by stubs here; real
# builds are covered by the other tests.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/wb-cli-test.XXXXXX")" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

cp -R "$ROOT/bin" "$ROOT/lib" "$ROOT/schema" "$ROOT/toolchain" "$TMP/"
export WINBUILD_HOME="$TMP/home"
WB="$TMP/bin/winbuild"
export PATH="$TMP/bin:$PATH"

# --- stubs: each reads its behaviour from the project folder it is given
cat > "$TMP/lib/rust.sh" <<'STUB'
wb_cargo() {
  local dir="$1"
  [ ! -f "$dir/log" ] || cat "$dir/log" >&2
  [ ! -f "$dir/sleep" ] || { sleep 300 & echo $! > "$dir/pid"; wait; }
  [ ! -f "$dir/exe" ] || python3 - "$dir" $(cat "$dir/exe") <<'PY'
import json, sys
print(json.dumps({"reason": "compiler-artifact", "manifest_path": sys.argv[1] + "/Cargo.toml",
                  "target": {"kind": ["bin"]}, "filenames": [f"{sys.argv[1]}/x86_64-pc-windows-msvc/{f}" for f in sys.argv[2:]]}))
PY
  return "$(cat "$dir/rc")"
}
STUB
cat > "$TMP/lib/verify.sh" <<'STUB'
wb_gate() { if grep -q good "$1"/*.exe; then echo "gate: passed"; else echo "gate: error WB_DLL_MISSING app.exe: x.dll is missing"; return 1; fi; }
wb_verify() { echo "winbuild: verify failed: not a PE/COFF binary: $1" >&2; return 1; }
STUB
echo 'wb_flutter() { echo "args: $*"; }' > "$TMP/lib/flutter.sh"
echo 'wb_inno() { echo "must not run in a sandbox"; }' > "$TMP/lib/inno.sh"
echo 'wb_sign() { [ "$WINBUILD_SIGN_REQUIRED" = 1 ] || return 0; echo "winbuild: WINBUILD_SIGN_CERT is not set (WINBUILD_SIGN_REQUIRED=1)" >&2; return 1; }' > "$TMP/lib/sign.sh"

WINE="$WINBUILD_HOME/wine/Wine Devel.app/Contents/Resources/wine/bin/wine"
mkdir -p "$(dirname "$WINE")"
printf '#!/bin/sh\necho wine-11.23\n' > "$WINE"
chmod +x "$WINE"

crate() { # <name> <rc> [log text]
  mkdir -p "$TMP/p/$1/x86_64-pc-windows-msvc"
  touch "$TMP/p/$1/Cargo.toml"
  echo "$2" > "$TMP/p/$1/rc"
  [ "$#" -lt 3 ] || printf '%b' "$3" > "$TMP/p/$1/log"
}

# expect <exit code> <WB_CODE or -> <args...>: checks stdout, schema, and both codes; keeps $OUT
cat > "$TMP/check.py" <<'PY'
import json, sys
schema, text, rc, code = json.load(open(sys.argv[1])), sys.argv[2], int(sys.argv[3]), sys.argv[4]
types = {"object": dict, "array": list, "string": str, "integer": int, "boolean": bool, "null": type(None)}
def valid(value, rule, path="$"):
    names = rule.get("type", [])
    names = [names] if isinstance(names, str) else names
    if names and not any(isinstance(value, types[n]) and not (n == "integer" and isinstance(value, bool)) for n in names):
        sys.exit(f"{path}: {value!r} is not {names}")
    if "const" in rule and value != rule["const"] or "enum" in rule and value not in rule["enum"]:
        sys.exit(f"{path}: unexpected value {value!r}")
    if isinstance(value, dict) and "properties" in rule:
        for k in rule.get("required", []):
            if k not in value: sys.exit(f"{path}.{k} is missing")
        for k, v in value.items():
            if k not in rule["properties"]: sys.exit(f"{path}.{k} is not in the schema")
            valid(v, rule["properties"][k], f"{path}.{k}")
    if isinstance(value, list):
        if len(value) > rule.get("maxItems", len(value)): sys.exit(f"{path}: too many items")
        for i, v in enumerate(value): valid(v, rule.get("items", {}), f"{path}[{i}]")
result = json.loads(text)  # fails on anything besides one object
valid(result, schema)
got = result["error"]["code"] if result["error"] else "-"
if (result["exitCode"], rc, got, result["ok"]) != (rc, rc, code, code == "-"):
    sys.exit(f"expected {code} (exit {rc}), got {got} (reported {result['exitCode']}, exit {rc})")
PY
expect() {
  local want="$1" code="$2" rc=0
  shift 2
  OUT="$("$WB" "$@" --json 2>"$TMP/stderr")" || rc=$?
  [ "$rc" -eq "$want" ] || fail "winbuild $*: exit $rc, expected $want: $OUT"
  python3 "$TMP/check.py" "$TMP/schema/winbuild.result.v1.json" "$OUT" "$rc" "$code" || fail "winbuild $*: $OUT"
}
field() { python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(eval(sys.argv[2], {"d": d}))' "$OUT" "$1"; }

# 1. Every command in the table has a handler, and a script in the recipes folder is a command.
(
  WINBUILD_ROOT="$ROOT"
  . "$ROOT/lib/env.sh"
  . "$ROOT/lib/cli.sh"
  for c in $(_wb_cli_names); do
    declare -F "_wb_cmd_$(printf '%s' "$c" | tr - _)" >/dev/null || fail "help lists '$c' but it has no handler"
  done
)
mkdir -p "$WINBUILD_HOME/recipes"
printf '# Recipe: my installer\necho "recipe got: $*"\n[ -f "$WINBUILD_ROOT/lib/env.sh" ]\n' > "$WINBUILD_HOME/recipes/my-app.sh"
echo 'echo wrong' > "$WINBUILD_HOME/recipes/explain.sh"
HELP="$("$WB" help)"
[[ "$HELP" == *"winbuild my-app"*"my installer"* ]] || fail "recipe is not in help: $HELP"
[ "$(grep -c 'winbuild explain' <<< "$HELP")" -eq 1 ] || fail "a recipe replaced a built-in command: $HELP"
expect 0 - my-app one
grep -q 'recipe got: one' "$WINBUILD_HOME/logs/last/output.log" || fail "recipe did not get its arguments"
expect 2 WB_USAGE my-ap. # a name is not a pattern
expect 2 WB_USAGE buil.
printf 'false\necho done\n' > "$WINBUILD_HOME/recipes/half.sh"
expect 5 WB_BUILD_FAILED half
touch "$WINBUILD_HOME/recipes/help.sh" "$WINBUILD_HOME/recipes/a|b.sh"
[ "$("$WB" help | grep -c 'recipe:')" -eq 2 ] || fail "a recipe that cannot run is in help"
[[ "$("$WB" build --help)" == *--stack* ]] || fail "no per-command help"

# 2. Usage
expect 2 WB_USAGE biuld
[ "$(field 'd["error"]["next"][0]')" = "winbuild build" ] || fail "no suggestion for a typo: $OUT"
expect 2 WB_USAGE build --nope
expect 2 WB_USAGE build --arch
expect 2 WB_USAGE build "$TMP" -- --release # expect appends --json, which lands after --
expect 2 WB_USAGE explain WB_NOPE
for flag in --version -x; do expect 2 WB_USAGE "$flag"; done
expect 2 WB_USAGE explain -x
expect 2 WB_USAGE bootstrap --accept-licence # a typo is not consent
expect 0 - help
[[ "$(field 'd["data"]["help"]')" == *"winbuild build"* ]] || fail "help is not in the result: $OUT"
expect 0 - explain WB_LOCK_BUSY
expect 0 - explain WB_VCRT_MISSING # diagnostics carry these, so explain must know them
for code in $(grep -oE '"WB_[A-Z_]+"' "$ROOT/lib/pe_gate.py" | tr -d '"' | sort -u); do
  expect 0 - explain "$code"
done
rc=0
OUT="$(PATH=/usr/bin:/bin "$WB" biuld --json)" || rc=$?
[ "$(field 'd["error"]["next"][0]')" = "$WB build" ] || fail "next must be runnable when winbuild is not on PATH: $OUT"

# 2b. Microsoft's terms need a person: the answer names them and the command that accepts them.
export WINBUILD_LLVM_URL="file://$TMP/none" # nothing may be downloaded, even if this breaks
unset XWIN_ACCEPT_LICENSE
expect 9 WB_CONSENT_REQUIRED bootstrap
[ "$(field 'd["error"]["next"]')" = "['winbuild bootstrap --json --accept-license']" ] || fail "no command to accept with: $OUT"
[ "$(field '"Windows SDK" in d["error"]["message"] and "https://go.microsoft.com/fwlink/?LinkId=2086102" in d["error"]["message"]')" = True ] || fail "the terms are not named: $OUT"
[ "$(field 'd["error"]["retryable"], d["runId"]')" = "(False, None)" ] || fail "bootstrap started without consent: $OUT"
expect 0 - explain WB_CONSENT_REQUIRED
[ "$(field 'd["data"]["exitCode"]')" = 9 ] || fail "explain: $OUT"

# 3. Detection
crate ok 0
expect 0 - detect "$TMP/p/ok"
[ "$(field 'd["data"]["stack"]')" = rust ] || fail "rust not detected: $OUT"
expect 2 WB_USAGE build "$TMP/p/ok" --arch mips
for empty in "" ,; do expect 2 WB_USAGE build "$TMP/p/ok" --arch "$empty"; done
expect 3 WB_PROJECT_NOT_FOUND build "$TMP/nowhere"
expect 3 WB_PROJECT_NOT_DETECTED build "$TMP"
[[ "$(field 'd["error"]["next"]')" == *p/ok* ]] || fail "no hint about nested projects: $OUT"
[ "$(field 'd["data"]["candidates"][0]["stack"]')" = rust ] || fail "nested projects not listed: $OUT"
rc=0
OUT="$("$WB" build "$TMP" --arch x64,arm64 --json -- --features "a b")" || rc=$?
[ "$(field 'd["error"]["next"][0]')" = "winbuild build $TMP/p/ok --arch x64,arm64 --json -- --features 'a b'" ] || fail "suggested command lost the options: $OUT"
crate two 0
touch "$TMP/p/two/CMakeLists.txt"
expect 3 WB_PROJECT_AMBIGUOUS build "$TMP/p/two"
[[ "$(field 'd["error"]["next"]')" == *"--stack cmake"* ]] || fail "ambiguity without choices: $OUT"
expect 0 - detect "$TMP/p/two" --stack rust
mkdir "$TMP/p/go" "$TMP/p/winui" "$TMP/p/noflutterwin"
touch "$TMP/p/go/go.mod"
expect 3 WB_STACK_UNSUPPORTED build "$TMP/p/go"
echo '<Project><UseWinUI>true</UseWinUI></Project>' > "$TMP/p/winui/a.csproj"
expect 3 WB_STACK_UNSUPPORTED build "$TMP/p/winui"
printf 'dependencies:\n  flutter:\n    sdk: flutter\n' > "$TMP/p/noflutterwin/pubspec.yaml"
expect 3 WB_STACK_UNSUPPORTED build "$TMP/p/noflutterwin"

# A framework owns the files next to it only until the caller names one of them.
mkdir -p "$TMP/p/app/windows" "$TMP/p/app/lib" "$TMP/p/pkg" "$TMP/p/locked/no" "$TMP/p/old"
printf 'dependencies:\n  flutter:\n    sdk: flutter\n' | tee "$TMP/p/app/pubspec.yaml" > "$TMP/p/pkg/pubspec.yaml"
touch "$TMP/p/app/windows/CMakeLists.txt" "$TMP/p/app/lib/main.dart" "$TMP/p/app/setup.iss"
for how in "$TMP/p/app/setup.iss" "$TMP/p/app --stack inno"; do
  # shellcheck disable=SC2086
  expect 0 - detect $how
  [ "$(field 'd["data"]["stack"]')" = inno ] || fail "named project ignored: $OUT"
done
expect 0 - detect "$TMP/p/app"
[ "$(field 'd["data"]["stack"]')" = flutter ] || fail "Flutter app not detected: $OUT"
expect 3 WB_STACK_UNSUPPORTED detect "$TMP/p/pkg"
[ "$(field 'd["error"]["next"]')" = "[]" ] || fail "flutter create suggested for a package: $OUT"
echo '<Project><!-- <UseWinUI>true</UseWinUI> --><TargetFrameworks>net48;net10.0</TargetFrameworks></Project>' > "$TMP/p/old/a.csproj"
expect 0 - detect "$TMP/p/old"
echo '<Project><TargetFramework>net48</TargetFramework></Project>' > "$TMP/p/old/a.csproj"
expect 3 WB_STACK_UNSUPPORTED detect "$TMP/p/old"
chmod 000 "$TMP/p/locked/no"
expect 3 WB_PROJECT_NOT_DETECTED detect "$TMP/p/locked"
chmod 700 "$TMP/p/locked/no"

# NSIS: .nsi is a project, .nsh is not; no Wine is needed; a missing compiler names its formula.
mkdir "$TMP/p/nsis" "$TMP/p/nsh"
touch "$TMP/p/nsis/a.nsi" "$TMP/p/nsis/common.nsh" "$TMP/p/nsh/common.nsh"
expect 0 - detect "$TMP/p/nsis"
[ "$(field 'd["data"]["stack"], len(d["data"]["candidates"])')" = "('nsis', 1)" ] || fail "nsis not detected: $OUT"
expect 3 WB_PROJECT_NOT_DETECTED detect "$TMP/p/nsh"
rc=0
OUT="$(WINBUILD_HOMEBREW="$TMP/nobrew" PATH=/usr/bin:/bin sandbox-exec -p '(version 1)(allow default)(deny mach-register)' "$WB" build "$TMP/p/nsis" --json)" || rc=$?
[ "$rc" -eq 4 ] && [ "$(field 'd["error"]["code"], d["error"]["next"]')" = "('WB_TOOL_MISSING', ['brew install makensis'])" ] || fail "missing makensis: rc=$rc $OUT"
touch "$TMP/p/nsis/b.nsi"
expect 3 WB_PROJECT_AMBIGUOUS build "$TMP/p/nsis"
[[ "$(field 'd["error"]["next"]')" == *a.nsi*b.nsi* ]] || fail "two scripts without choices: $OUT"
rm "$TMP/p/nsis/b.nsi"
touch "$TMP/p/nsis/a.iss"
expect 3 WB_PROJECT_AMBIGUOUS build "$TMP/p/nsis"
[[ "$(field 'd["error"]["next"]')" == *"--stack nsis"* ]] || fail "nsi next to iss: $OUT"

# 4. Success requires output that passed verification
echo app.exe > "$TMP/p/ok/exe"
echo good > "$TMP/p/ok/x86_64-pc-windows-msvc/app.exe"
expect 0 - build "$TMP/p/ok" --out "$TMP/out"
[ "$(field 'd["verified"]')" = True ] && [ -f "$TMP/out/app.exe" ] || fail "verified output not published: $OUT"
[ "$(field 'd["artifacts"][1]["path"]')" = "$TMP/out/app.exe" ] || fail "artifact not reported: $OUT"
echo bad > "$TMP/p/ok/x86_64-pc-windows-msvc/app.exe"
expect 6 WB_VERIFY_FAILED build "$TMP/p/ok" --out "$TMP/out"
grep -q good "$TMP/out/app.exe" || fail "output that failed verification was published"
# One output folder can collect several projects; nothing of another project or of the user goes.
crate helper 0
echo helper.exe > "$TMP/p/helper/exe"
echo good > "$TMP/p/helper/x86_64-pc-windows-msvc/helper.exe"
mkdir -p "$TMP/out/data/flutter_assets"
touch "$TMP/out/data/flutter_assets/user.txt"
expect 0 - build "$TMP/p/helper" --out "$TMP/out"
[ -f "$TMP/out/app.exe" ] && [ -f "$TMP/out/helper.exe" ] && [ -f "$TMP/out/data/flutter_assets/user.txt" ] \
  || fail "publishing removed files it does not own: $(cd "$TMP/out" && find . -type f)"
echo tool.exe > "$TMP/p/helper/exe"
echo good > "$TMP/p/helper/x86_64-pc-windows-msvc/tool.exe"
expect 0 - build "$TMP/p/helper" --out "$TMP/out"
[ ! -e "$TMP/out/helper.exe" ] && [ -f "$TMP/out/tool.exe" ] || fail "renamed output left the old file behind"
echo "tool.exe tool.exe" > "$TMP/p/helper/exe"
expect 5 WB_BUILD_FAILED build "$TMP/p/helper"
crate nothing 0
expect 5 WB_BUILD_FAILED build "$TMP/p/nothing"

# 5. Tool failures map to documented codes whatever the tool's own status was
crate tool 127 '/x/rust.sh: line 9: cargo: command not found\n'
expect 4 WB_TOOL_MISSING build "$TMP/p/tool"
crate net 101 'winbuild: failed to download https://x\n'
expect 7 WB_DOWNLOAD_FAILED build "$TMP/p/net"
[ "$(field 'd["error"]["retryable"]')" = True ] || fail "download failure should be retryable"
crate baddep 101 'error: failed to get `foo` as a dependency of package `x`\nwarning: spurious network error: Could not resolve host: x\n'
expect 5 WB_BUILD_FAILED build "$TMP/p/baddep" # retrying would never help
crate lock 1 'winbuild: timed out waiting for lock x\n'
expect 8 WB_LOCK_BUSY build "$TMP/p/lock"
echo x > "$TMP/x.exe"
expect 6 WB_VERIFY_FAILED verify "$TMP/x.exe"
expect 6 WB_SIGN_FAILED sign "$TMP/x.exe"

# 6. Diagnostics: located, deduplicated, capped
many="$(for i in $(seq 1 25); do printf 'error[E0308]: problem %s\\n --> src/main.rs:%s:5\\n' "$i" "$i"; done)"
crate rusterr 101 "error[E0308]: problem 1\n --> src/main.rs:1:5\n  |\n1 | x\n  | - ^^^ expected i32\n\n$many\nerror: could not compile \`x\`\n"
expect 5 WB_BUILD_FAILED build "$TMP/p/rusterr"
[ "$(field 'len(d["diagnostics"]), d["diagnosticsTruncated"], d["diagnostics"][0]["message"]')" = "(20, 6, 'problem 1: expected i32')" ] || fail "diagnostics: $OUT"
crate mixed 1 '/My App (v2)/a.cpp(3,7): error: undeclared\nPreprocessingError on line 6 in Z:\\w\\b.iss: no file.\r\nlib/main.dart:2:1: Error: oops\np.cs(1,9): error CS0029: cannot convert [/p/b.csproj]\nCMake Error at CMakeLists.txt:4 (find_package):\n  Could not find X\n'
expect 5 WB_BUILD_FAILED build "$TMP/p/mixed"
[ "$(field '[(x.get("file"), x.get("line")) for x in d["diagnostics"]]')" = "[('/My App (v2)/a.cpp', 3), ('/w/b.iss', 6), ('lib/main.dart', 2), ('p.cs', 1), ('CMakeLists.txt', 4)]" ] || fail "mixed diagnostics: $OUT"
run="$(field 'd["runId"]')"
expect 0 - logs "$run" --tail 2
[ "$(field 'd["runId"], len(d["data"]["tail"])')" = "('$run', 2)" ] || fail "logs: $OUT"

# 7. --json after -- belongs to the tool; text mode keeps tool output off stdout
"$WB" flutter --json app -- --json > "$TMP/pass.json"
python3 "$TMP/check.py" "$TMP/schema/winbuild.result.v1.json" "$(cat "$TMP/pass.json")" 0 - || fail "global --json before --"
grep -q 'args: app -- --json' "$WINBUILD_HOME/logs/last/output.log" || fail "--json after -- was consumed"
"$WB" flutter app > "$TMP/text" 2> "$TMP/text.err"
grep -q 'args: app' "$TMP/text.err" && ! grep -q 'args: app' "$TMP/text" || fail "tool output is not on stderr"

# 8. Interrupt: tools stop and the result says so
crate slow 0
touch "$TMP/p/slow/sleep"
"$WB" build "$TMP/p/slow" --json > "$TMP/int.json" 2>/dev/null &
pid=$!
for _ in $(seq 1 50); do [ -s "$TMP/p/slow/pid" ] && break; sleep 0.1; done
kill -TERM "$pid"
rc=0
wait "$pid" || rc=$?
OUT="$(cat "$TMP/int.json")"
[ "$rc" -eq 130 ] && [ "$(field 'd["status"]')" = interrupted ] || fail "interrupt: rc=$rc $OUT"
sleep 0.3
! kill -0 "$(cat "$TMP/p/slow/pid")" 2>/dev/null || fail "tools survived the interrupt"

# 9. Sandboxes and internal errors still answer in JSON
mkdir "$TMP/p/inno"
touch "$TMP/p/inno/a.iss"
expect 2 WB_USAGE build "$TMP/p/inno" --arch "" # usage errors win over the environment
rc=0
OUT="$("$WB" build "$TMP/p/inno" --json -- "/O$TMP/elsewhere")" || rc=$?
[ "$rc" -eq 2 ] || fail "/O would bypass verification: rc=$rc $OUT"
in_sandbox() { local profile="$1"; shift; sandbox-exec -p "$profile" "$WB" build "$@"; }
mkdir "$TMP/p/한글 앱"
touch "$TMP/p/한글 앱/a.iss"
for py in python3 /usr/bin/python3; do # the system Python is older and stricter about encodings
  mkdir -p "$TMP/py"
  ln -sf "$(command -v "$py")" "$TMP/py/python3"
  rc=0
  OUT="$(PATH="$TMP/py:$PATH" LC_ALL=ko_KR.UTF-8 in_sandbox '(version 1)(allow default)(deny mach-register)' "$TMP/p/한글 앱" --json -- "/DName=a b")" || rc=$?
  [ "$rc" -eq 10 ] && [ "$(field 'd["error"]["next"][0]')" = "winbuild build --json '$TMP/p/한글 앱' -- '/DName=a b'" ] || fail "sandboxed Wine: rc=$rc $OUT"
done
# Flutter needs Wine only until its compiler has been built for macOS, per architecture
mkdir -p "$TMP/sdk/bin/internal" "$TMP/sdk/bin/cache/dart-sdk"
echo engine > "$TMP/sdk/bin/internal/engine.version"
printf '7%039d\n' 0 > "$TMP/sdk/bin/cache/dart-sdk/revision"
echo '{"engineRevision": "engine"}' > "$TMP/sdk/bin/cache/flutter.version.json"
touch "$TMP/sdk/bin/cache/flutter_tools.snapshot"
export WINBUILD_FLUTTER_ROOT="$TMP/sdk"
rc=0
OUT="$(in_sandbox '(version 1)(allow default)(deny mach-register)' "$TMP/p/app" --stack flutter --json)" || rc=$?
[ "$rc" -eq 10 ] && [ "$(field 'd["error"]["next"][1]')" = "winbuild gen-snapshot $TMP/p/app" ] || fail "sandboxed Flutter without gen-snapshot: rc=$rc $OUT"
AOT="$(. "$TMP/lib/env.sh"; . "$TMP/lib/flutter_sdk.sh"; _wb_gs_dir "$TMP/sdk" x64)"
mkdir -p "$AOT"
touch "$AOT/gen_snapshot"
chmod +x "$AOT/gen_snapshot"
rc=0
OUT="$(in_sandbox '(version 1)(allow default)(deny mach-register)' "$TMP/p/app" --stack flutter --json)" || rc=$?
[ "$rc" -ne 10 ] || fail "sandboxed Flutter with gen-snapshot still asks for Wine: $OUT"
rc=0
OUT="$(in_sandbox '(version 1)(allow default)(deny mach-register)' "$TMP/p/app" --stack flutter --arch x64,arm64 --json)" || rc=$?
[ "$rc" -eq 10 ] || fail "arm64 has no gen_snapshot, so it needs Wine: rc=$rc $OUT"
# Without Rosetta or without Wine the answer is not "run it outside the sandbox"
no_rosetta='(version 1)(allow default)(deny file-read* (subpath "/Library/Apple/usr"))'
rc=0
OUT="$(in_sandbox "$no_rosetta" "$TMP/p/inno" --json 2>/dev/null)" || rc=$?
[ "$rc" -eq 4 ] && [ "$(field 'd["error"]["next"]')" = "['softwareupdate --install-rosetta']" ] || fail "Inno Setup without Rosetta: rc=$rc $OUT"
rc=0
OUT="$(in_sandbox "$no_rosetta" "$TMP/p/app" --stack flutter --arch arm64 --json 2>/dev/null)" || rc=$?
[ "$rc" -eq 4 ] && [ "$(field 'd["error"]["next"][0]')" = "winbuild gen-snapshot $TMP/p/app" ] || fail "Flutter without Rosetta: rc=$rc $OUT"
mv "$WINE" "$WINE.away"
expect 4 WB_TOOL_MISSING build "$TMP/p/inno"
[ "$(field 'd["error"]["next"]')" = "['winbuild bootstrap --json']" ] || fail "no hint how to install Wine: $OUT"
# An installed Wine that does not start is not the project's fault either
printf '#!/bin/sh\nexit 1\n' > "$WINE"
chmod +x "$WINE"
expect 4 WB_TOOL_MISSING build "$TMP/p/inno"
[ "$(field '"does not start" in d["error"]["message"], d["error"]["next"]')" = "(True, ['winbuild bootstrap --json'])" ] || fail "broken Wine: $OUT"
expect 4 WB_TOOL_MISSING build "$TMP/p/app" --stack flutter --arch arm64
[ "$(field 'd["error"]["next"]')" = "['winbuild bootstrap --json', 'winbuild gen-snapshot $TMP/p/app']" ] || fail "Flutter with a broken Wine: $OUT"
export WINBUILD_GEN_SNAPSHOT=wine
expect 4 WB_TOOL_MISSING build "$TMP/p/app" --stack flutter
[ "$(field 'd["error"]["next"]')" = "['winbuild bootstrap --json']" ] || fail "suggested a command that changes nothing: $OUT"
mv "$WINE.away" "$WINE"
unset WINBUILD_GEN_SNAPSHOT WINBUILD_FLUTTER_ROOT
expect 3 WB_PROJECT_NOT_FOUND gen-snapshot "$TMP/no-app"
rc=0
OUT="$(in_sandbox "(version 1)(allow default)(deny file-write* (subpath \"$WINBUILD_HOME\"))" "$TMP/p/ok")" || rc=$?
[ "$rc" -eq 10 ] || fail "read-only home: rc=$rc $OUT"
rc=0
OUT="$(TMPDIR=/nonexistent "$WB" build "$TMP/p/ok" --json 2>/dev/null)" || rc=$?
[ "$rc" -eq 1 ] && [ "$(field 'd["error"]["code"]')" = WB_INTERNAL ] || fail "internal error without a result: rc=$rc $OUT"

# 10. Old logs are pruned; other files in the folder are not
mkdir -p "$WINBUILD_HOME/logs/20200101-000000-1"
for i in $(seq 1 60); do mkdir -p "$WINBUILD_HOME/logs/20300101-000000-$i"; done
touch "$WINBUILD_HOME/logs/keep.log"
expect 0 - flutter app
[ ! -e "$WINBUILD_HOME/logs/20200101-000000-1" ] && [ -f "$WINBUILD_HOME/logs/keep.log" ] || fail "log pruning"

echo "PASS: cli.test.sh"
