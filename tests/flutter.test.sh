#!/usr/bin/env bash
# lib/flutter.sh on a freshly checked-out app (no .dart_tool, build/, or ephemeral files) that
# uses a Dart-only Windows plugin (shared_preferences), a C++ plugin (url_launcher), and a
# package with native assets (sqlite3). Each of these can go missing while the build "succeeds".
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/env.sh
. "$ROOT/lib/env.sh"
# shellcheck source=../lib/flutter.sh
. "$ROOT/lib/flutter.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/wb-flutter-test.XXXXXX")"
APP="$TMP/app"
OUT="$TMP/out"
cleanup() {
  local h
  h="$(wb_path_hash "$(cd "$APP" 2>/dev/null && pwd)")"
  rm -rf "$WINBUILD_CACHE/flutter-runner/$h" "$WINBUILD_CACHE/flutter-stage/$h" \
    "$WINBUILD_HOME/run/flutter-app-$h.lock" \
    "$WINBUILD_CACHE/published/$(wb_path_hash "$(cd "$OUT" 2>/dev/null && pwd)")" "$TMP"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

SDK="$(wb_flutter_root "")"
sdk_state() { ls "$SDK/bin/cache/artifacts/engine"; }
SDK_BEFORE="$(sdk_state)"

"$SDK/bin/flutter" create --platforms=windows --project-name wbapp "$APP" >/dev/null
(cd "$APP" && "$SDK/bin/flutter" pub add shared_preferences url_launcher sqlite3 >/dev/null)
cat > "$APP/lib/main.dart" <<'DART'
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:url_launcher/url_launcher.dart';

const fromCli = String.fromEnvironment('FROM_CLI');
const fromFile = String.fromEnvironment('FROM_FILE');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final prefs = await SharedPreferences.getInstance();
  print('$fromCli $fromFile ${prefs.getKeys()} ${sqlite3.version} ${await canLaunchUrl(Uri.parse('https://example.com'))}');
  runApp(const MaterialApp(home: Icon(Icons.add)));
}
DART
printf '# comment\nFROM_FILE="file, value"\n' > "$APP/defines.env"
rm -rf "$APP/.dart_tool" "$APP/build" "$APP/windows/flutter/ephemeral"

# 1. Argument validation
! wb_flutter "$APP" --arch mips 2>/dev/null || fail "unsupported arch accepted"
! wb_flutter "$APP" --debug 2>/dev/null || fail "--debug accepted"
! wb_flutter "$APP" --obfuscate 2>/dev/null || fail "--obfuscate without --split-debug-info accepted"

# 2. Fresh build. wb_flutter runs wb_gate itself, so success already means a closed DLL set,
#    a valid AOT snapshot, and every file named by NativeAssetsManifest.json.
build() {
  wb_flutter "$APP" --out "$OUT" --build-name 2.3.4 --build-number 7 \
    --dart-define "FROM_CLI=cli, a=b" --dart-define-from-file defines.env --split-debug-info "$TMP/symbols"
}
build
[ -s "$OUT/sqlite3.dll" ] || fail "native asset sqlite3.dll missing"
[ -s "$OUT/url_launcher_windows_plugin.dll" ] || fail "C++ plugin missing"
[ -s "$TMP/symbols/app.windows-x64.symbols" ] || fail "Dart symbols missing: $(ls "$TMP/symbols")"
strings -a "$OUT/data/app.so" > "$TMP/strings"
for want in SharedPreferencesWindows "cli, a=b" "file, value"; do
  grep -qF "$want" "$TMP/strings" || fail "app.so does not contain '$want'"
done
python3 - "$OUT/wbapp.exe" <<'PY' || fail "version resource is not 2.3.4+7"
import sys
sys.exit("2.3.4+7".encode("utf-16-le") not in open(sys.argv[1], "rb").read())
PY
"$WINBUILD_LLVM/bin/llvm-readobj" --coff-resources "$OUT/wbapp.exe" > "$TMP/resources"
for want in ICON MANIFEST; do
  grep -q "Type: $want" "$TMP/resources" || fail "$want resource missing from the runner"
done
[ "$(sdk_state)" = "$SDK_BEFORE" ] || fail "the user's Flutter SDK was modified"

# 3. Unchanged rebuild: no network, no AOT, and files winbuild did not create survive.
mkdir "$TMP/bin"
printf '#!/bin/sh\necho "unexpected download: $*" >&2\nexit 99\n' > "$TMP/bin/curl"
chmod +x "$TMP/bin/curl"
echo user > "$OUT/user-file.txt"
AOT_BEFORE="$(stat -f %m "$APP/build/windows/app.so")"
PATH="$TMP/bin:$PATH" build > "$TMP/second.log" 2>&1 || { cat "$TMP/second.log" >&2; fail "rebuild failed"; }
[ "$(stat -f %m "$APP/build/windows/app.so")" = "$AOT_BEFORE" ] || fail "unchanged rebuild re-ran AOT"
grep -q "no work to do" "$TMP/second.log" || fail "unchanged rebuild recompiled the runner"
[ -f "$OUT/user-file.txt" ] || fail "publish deleted a file it did not create"

# 4. A failed build keeps the previous output.
EXE_BEFORE="$(shasum "$OUT/data/app.so")"
echo "syntax error" >> "$APP/lib/main.dart"
! build >/dev/null 2>&1 || fail "broken Dart code built"
[ "$(shasum "$OUT/data/app.so")" = "$EXE_BEFORE" ] || fail "failed build changed the output"

echo "PASS: flutter.test.sh"
