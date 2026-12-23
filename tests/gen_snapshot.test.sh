#!/usr/bin/env bash
# The macOS gen_snapshot (winbuild gen-snapshot) must be interchangeable with gen_snapshot.exe.
# `winbuild gen-snapshot` itself compares their output before it installs anything; this covers
# what that single program cannot: qsort on many inputs, and which compiler a build uses.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/env.sh
. "$ROOT/lib/env.sh"
# shellcheck source=../lib/flutter_sdk.sh
. "$ROOT/lib/flutter_sdk.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/wb-gen-snapshot-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# --- ucrt_qsort.cc orders equal elements like the UCRT that gen_snapshot.exe contains ---
cat > "$TMP/main.cc" <<'CC'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
extern "C" void wb_qsort(void*, size_t, size_t, int (*)(const void*, const void*));
struct Item { int key; int id; char pad[8]; };
static int ByKey(const void* a, const void* b) {
  int x = static_cast<const Item*>(a)->key, y = static_cast<const Item*>(b)->key;
  return (x > y) - (x < y);
}
int main() {
  static Item a[3000], b[3000];
  unsigned seed = 1;
  int runs = 0;
  for (int round = 0; round < 4000; round++) {
    int n = round < 200 ? round % 20 : (seed >> 8) % (round % 50 ? 200 : 3000);
    int keys = 1 + round % 17 * (round % 5);  // few different keys, so many are equal
    for (int i = 0; i < n; i++) {
      seed = seed * 1103515245u + 12345u;
      int key = round % 7 == 0 ? i / 3 : round % 7 == 1 ? -i / 3 : (int)((seed >> 16) % keys);
      a[i] = {key, i, {}};
    }
    memcpy(b, a, sizeof(a));
    qsort(a, n, sizeof(Item), ByKey);
    wb_qsort(b, n, sizeof(Item), ByKey);
    if (memcmp(a, b, n * sizeof(Item)) != 0) { printf("differs: round %d, %d items\n", round, n); return 1; }
    runs++;
  }
  printf("same order in %d runs\n", runs);
  return 0;
}
CC
if python3 "$ROOT/lib/sandbox_probe.py" 2>/dev/null; then
  "$WINBUILD_LLVM/bin/clang-cl" --target=x86_64-pc-windows-msvc /winsysroot "$WINBUILD_SYSROOT" \
    "-fms-compatibility-version=$(wb_msc_compat)" /nologo /O2 /MT /DUCRT_QSORT_NAME=wb_qsort \
    -fuse-ld=lld "/Fo$TMP/" "/Fe$TMP/sort.exe" -- "$TMP/main.cc" "$ROOT/toolchain/gen_snapshot/ucrt_qsort.cc"
  wb_wine "$TMP/sort.exe" || fail "ucrt_qsort.cc does not order equal elements like the UCRT"
else
  echo "SKIP: Wine does not run here; qsort not compared"
fi

# --- a build uses the macOS compiler when it is installed for this Dart, else Wine ---
SDK="$TMP/sdk"
WINBUILD_HOME="$TMP/home"
mkdir -p "$SDK/bin/cache/dart-sdk" "$SDK/bin/internal"
use_flutter() { # <engine> <first digit of the Dart revision>
  echo "$1" > "$SDK/bin/internal/engine.version"
  echo "{\"engineRevision\": \"$1\"}" > "$SDK/bin/cache/flutter.version.json"
  touch "$SDK/bin/cache/flutter_tools.snapshot"
  printf '%s%039d\n' "$2" 0 > "$SDK/bin/cache/dart-sdk/revision"
}
use_flutter engine1 7
! wb_gen_snapshot_path "$SDK" x64 >/dev/null || fail "found a gen_snapshot that is not installed"
_wb_flutter_gen_snapshot_shim "$SDK" x64 | grep -q 'wb_wine .*gen_snapshot.exe' || fail "no fallback to Wine"

BIN="$(_wb_gs_dir "$SDK" x64)/gen_snapshot"
mkdir -p "$(dirname "$BIN")"
printf '#!/bin/sh\nprintf "<%%s>" "$@"\n' > "$BIN"
chmod +x "$BIN"
_wb_flutter_gen_snapshot_shim "$SDK" x64 > "$TMP/shim"
[ "$(bash "$TMP/shim" --elf=/a/b "x y")" = "<--elf=/a/b><x y>" ] || fail "the arguments do not reach the macOS gen_snapshot unchanged"
_wb_flutter_gen_snapshot_shim "$SDK" arm64 | grep -q wb_wine || fail "x64 was used for arm64"
WINBUILD_GEN_SNAPSHOT=wine _wb_flutter_gen_snapshot_shim "$SDK" x64 | grep -q wb_wine || fail "WINBUILD_GEN_SNAPSHOT=wine is ignored"

use_flutter engine2 8
! wb_gen_snapshot_path "$SDK" x64 >/dev/null || fail "a gen_snapshot of another Dart version was used"
use_flutter engine1 7
wb_gen_snapshot_path "$SDK" x64 >/dev/null || fail "the gen_snapshot is lost after switching back"
echo engine2 > "$SDK/bin/internal/engine.version" # checked out, but Flutter has not run yet
! wb_gen_snapshot_path "$SDK" x64 >/dev/null || fail "the gen_snapshot of the previous checkout was used"
use_flutter engine1 7

# --- a new compiler is accepted only if it fits the engine and writes what Google's writes ---
WINBUILD_WINE_BIN="$TMP/no-wine" # so official.txt decides
mkdir -p "$TMP/root/lib" "$TMP/engine"
cp -R "$ROOT/toolchain" "$TMP/root/"
cp "$ROOT/lib/sandbox_probe.py" "$TMP/root/lib/"
WINBUILD_ROOT="$TMP/root"
wb_flutter_root() { echo "$SDK"; }
wb_flutter_engine_ensure() { echo "$TMP/engine"; }
HASH=0123456789abcdef0123456789abcdef
OTHER=ffffffffffffffff0123456789abcdef
EIGHTS=88888888888888888888888888888888 # in real compilers and engines alike, but not a snapshot hash
OFFICIAL="$TMP/root/toolchain/gen_snapshot/official.txt"
# Stand-ins for the download and the build. The compiler writes "<snapshot hash>product <text>".
_wb_gs_fetch() { echo fetch >> "$TMP/built"; mkdir -p "$1/runtime/bin" "$1/buildtools/mac-arm64"; }
_wb_gs_toolchain() { :; }
_wb_gs_check_kernel() { touch "$2"; }
git() { :; }
_wb_gs_compile() {
  local dir="$1/$2/exe.stripped"
  echo "$3" >> "$TMP/built"
  mkdir -p "$dir"
  printf '#!/bin/bash\n# %s\nfor a in "$@"; do case "$a" in --elf=*) echo "x%sproduct good" > "${a#--elf=}" ;; esac; done\n' \
    "$EIGHTS" "$HASH" > "$dir/gen_snapshot"
  chmod +x "$dir/gen_snapshot"
}
official() { # <what Google's compiler writes>
  local sum
  sum="$(echo "x${HASH}product $1" | shasum -a 256 | cut -d' ' -f1)"
  printf 'engine1 %s %s\n' x64 "$sum" arm64 "$sum" > "$OFFICIAL"
}
engine() { echo "xx${EIGHTS}xx$1" > "$TMP/engine/flutter_windows.dll"; }
fresh() { rm -rf "${WINBUILD_HOME:?}/gen_snapshot"; : > "$TMP/built"; }
run() { wb_gen_snapshot "$@" > "$TMP/log" 2>&1; }
installed() { [ -x "$(_wb_gs_dir "$SDK" "$1")/gen_snapshot" ]; }

engine "$HASH"
official good
fresh
run && installed x64 && installed arm64 && _wb_gs_compared "$SDK" x64 || fail "a correct compiler was refused: $(cat "$TMP/log")"
run && [ "$(wc -l < "$TMP/built")" -eq 3 ] || fail "built again although nothing changed"

engine "$OTHER"
fresh
! run && ! installed x64 || fail "installed a compiler that the engine refuses"
engine "$HASH"

official other
fresh
! run && ! installed x64 || fail "installed a compiler that writes something else"

echo "# nothing listed" > "$OFFICIAL"
fresh
run && grep -q '^winbuild: warning: .*not compared' "$TMP/log" && installed x64 && ! _wb_gs_compared "$SDK" x64 \
  || fail "an unchecked compiler is not reported: $(cat "$TMP/log")"
# Once there is something to compare with, every unchecked compiler is judged, not only the first.
official other
! run && ! installed x64 && ! installed arm64 || fail "a wrong compiler stayed installed: $(cat "$TMP/log")"

official good
fresh
run || fail "$(cat "$TMP/log")"
echo "// more checks" >> "$TMP/root/toolchain/gen_snapshot/check.dart"
! _wb_gs_compared "$SDK" x64 || fail "a compiler counts as checked by a check.dart it never saw"
run && _wb_gs_compared "$SDK" x64 && [ "$(wc -l < "$TMP/built")" -eq 3 ] || fail "a changed check.dart needs a check, not a build"
echo engine1b > "$SDK/bin/internal/engine.version"
echo '{"engineRevision": "engine1b"}' > "$SDK/bin/cache/flutter.version.json"
installed x64 && ! _wb_gs_compared "$SDK" x64 || fail "another engine with the same Dart needs a check"
use_flutter engine1 7
echo "is_official_build = true" >> "$TMP/root/toolchain/gen_snapshot/args.gn"
! installed x64 || fail "changed build settings keep the old compiler"

fresh
run & # both start before either has installed anything
wb_gen_snapshot > "$TMP/log2" 2>&1 || fail "$(cat "$TMP/log2")"
wait $! || fail "$(cat "$TMP/log")"
[ "$(grep -c fetch "$TMP/built")" -eq 1 ] || fail "two runs at the same time both built it"

! run /no/such/app && grep -q 'app directory not found' "$TMP/log" || fail "a wrong app folder was ignored"
! run --arch x64, arm64 || fail "a stray word after --arch was ignored"
! run "$SDK" extra || fail "a second folder was ignored"
fresh
git() { echo "error: patch failed: runtime/BUILD.gn:142" >&2; return 1; }
! run && grep -q '^  error: patch failed' "$TMP/log" && grep -q 'does not fit Dart' "$TMP/log" || fail "a patch that does not fit: $(cat "$TMP/log")"

echo "PASS: gen_snapshot"
