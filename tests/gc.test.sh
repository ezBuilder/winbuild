#!/usr/bin/env bash
# lib/gc.sh deletes only what can be fetched or built again, lib/bootstrap.sh installs nothing
# that failed its checksum, and lib/jobserver.py keeps parallel builds within one job limit.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/wb-gc-test.XXXXXX")" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

export WINBUILD_HOME="$TMP/home"
# shellcheck source=../lib/env.sh
. "$ROOT/lib/env.sh"
# shellcheck source=../lib/gc.sh
. "$ROOT/lib/gc.sh"
# shellcheck source=../lib/bootstrap.sh
. "$ROOT/lib/bootstrap.sh"

# --- a home with a full LLVM, downloads, old and current caches, and the user's outputs
FULL="$WINBUILD_HOME/toolchain/LLVM-1-macOS"
mkdir -p "$FULL/bin" "$FULL/lib/clang/9/include" "$FULL/lib/clang/9/lib" "$WINBUILD_HOME/dl" "$WINBUILD_HOME/xwin-cache" \
  "$WINBUILD_HOME/out/app" "$WINBUILD_WINE_BIN/../share/wine/gecko" "$WINBUILD_WINE_BIN/../share/wine/nls"
printf '#!/bin/sh\necho "clang version 1.2.3"\n' > "$FULL/bin/clang-9"
ln -s clang-9 "$FULL/bin/clang"
ln -s clang "$FULL/bin/clang-cl"
for t in lld-link llvm-lib llvm-rc llvm-mt llvm-readobj clang-scan-deps llvm-nm mlir-opt; do cp "$FULL/bin/clang-9" "$FULL/bin/$t"; done
chmod +x "$FULL"/bin/*
touch "$FULL/lib/clang/9/include/x.h" "$FULL/lib/clang/9/lib/big.a" "$WINBUILD_HOME/dl/a.tar.xz" "$WINBUILD_HOME/out/app/app.exe"
ln -s "$FULL" "$WINBUILD_LLVM"
mkdir "$TMP/project"
for c in live old gone; do wb_mark_used "$WINBUILD_CACHE/cargo/$c" "$TMP/project"; done
wb_mark_used "$WINBUILD_CACHE/cargo/gone" "$TMP/deleted-project"
touch -t 202001010000 "$WINBUILD_CACHE/cargo/old/.wb-used"
mkdir -p "$WINBUILD_CACHE/cargo/unmarked"
wb_mark_used "$WINBUILD_CACHE/cargo/external" "/Volumes/not-connected-$$/project"
mkdir "$WINBUILD_HOME/toolchain/.install.dead" "$WINBUILD_HOME/.install.running"
touch -t 202001010000 "$WINBUILD_HOME/toolchain/.install.dead"

state() { (cd "$WINBUILD_HOME" && find . ! -path './run*' | sort); }
BEFORE="$(state)"
OUT="$(wb_gc --dry-run)"
[ "$(state)" = "$BEFORE" ] || fail "--dry-run changed something"
grep -q "would free" <<< "$OUT" || fail "no summary: $OUT"

wb_gc > "$TMP/log" || fail "gc failed: $(cat "$TMP/log")"
for gone in toolchain/LLVM-1-macOS dl cache/cargo/old cache/cargo/gone toolchain/.install.dead "wine/Wine Devel.app/Contents/Resources/wine/share/wine/gecko"; do
  [ ! -e "$WINBUILD_HOME/$gone" ] || fail "$gone was kept"
done
for kept in out/app/app.exe cache/cargo/live cache/cargo/unmarked cache/cargo/external .install.running xwin-cache "wine/Wine Devel.app/Contents/Resources/wine/share/wine/nls"; do
  [ -e "$WINBUILD_HOME/$kept" ] || fail "$kept was removed" # xwin-cache: the sysroot is not complete here
done
[ "$("$WINBUILD_LLVM/bin/clang-cl")" = "clang version 1.2.3" ] || fail "the slim LLVM does not run"
[ -f "$WINBUILD_LLVM/lib/clang/9/include/x.h" ] && [ ! -e "$WINBUILD_LLVM/bin/mlir-opt" ] && [ ! -e "$WINBUILD_LLVM/lib/clang/9/lib" ] \
  || fail "wrong files in the slim LLVM: $(cd "$WINBUILD_LLVM" && find . -type f)"
wb_gc | grep -q "freed 0 MB" || fail "a second gc found more to remove"

# Caches moved to another disk are cleaned there; a build in progress stops gc altogether.
mv "$WINBUILD_CACHE" "$TMP/other-disk"
ln -s "$TMP/other-disk" "$WINBUILD_CACHE"
wb_mark_used "$WINBUILD_CACHE/cargo/gone" "$TMP/deleted-project"
wb_gc >/dev/null || fail "gc failed with a linked cache folder"
[ ! -e "$TMP/other-disk/cargo/gone" ] && [ -e "$TMP/other-disk/cargo/live" ] || fail "linked cache not cleaned"
mkdir -p "$WINBUILD_HOME/logs/20260101-000000-$$" "$WINBUILD_HOME/dl"
if wb_gc >/dev/null 2>&1; then fail "gc ran during a build"; fi
[ -d "$WINBUILD_HOME/dl" ] || fail "gc removed files during a build"
touch "$WINBUILD_HOME/logs/20260101-000000-$$/rc"

# A LLVM that turns out incomplete must not replace the working one.
rm -r "$WINBUILD_HOME/toolchain"
mkdir -p "$FULL/bin"
for t in clang-cl lld-link llvm-lib llvm-rc llvm-mt llvm-readobj clang-scan-deps llvm-nm mlir-opt; do printf '#!/bin/sh\nexit 1\n' > "$FULL/bin/$t"; chmod +x "$FULL/bin/$t"; done
ln -sfn "$FULL" "$WINBUILD_LLVM"
if wb_gc >/dev/null 2>&1; then fail "gc accepted a LLVM that does not run"; fi
[ -x "$FULL/bin/clang-cl" ] && [ "$(readlink "$WINBUILD_LLVM")" = "$FULL" ] || fail "gc broke the installed LLVM"
if wb_gc --days x 2>/dev/null; then fail "--days accepted a word"; fi

# --- archives are unpacked while downloading, but only used when the checksum matches
mkdir -p "$TMP/src/pkg/bin"
echo tool > "$TMP/src/pkg/bin/tool"
echo big > "$TMP/src/pkg/bin/unwanted"
tar -C "$TMP/src" -cJf "$TMP/pkg.tar.xz" pkg
SHA="$(shasum -a 256 "$TMP/pkg.tar.xz" | cut -d' ' -f1)"
_wb_install_archive "file://$TMP/pkg.tar.xz" "$SHA" "$TMP/inst/pkg" --strip-components=1 '*/bin/tool' >/dev/null || fail "install failed"
[ "$(cd "$TMP/inst/pkg" && find . -type f)" = ./bin/tool ] || fail "unwanted files unpacked"
if _wb_install_archive "file://$TMP/pkg.tar.xz" "${SHA/[0-9a-f]/x}" "$TMP/inst/pkg" 2>/dev/null >&2; then fail "wrong checksum accepted"; fi
head -c 100 "$TMP/pkg.tar.xz" > "$TMP/cut.tar.xz"
if _wb_install_archive "file://$TMP/cut.tar.xz" "$(shasum -a 256 "$TMP/cut.tar.xz" | cut -d' ' -f1)" "$TMP/inst/pkg" >/dev/null 2>&1; then fail "truncated archive accepted"; fi
if ERR="$(_wb_install_archive "file://$TMP/none" "$SHA" "$TMP/inst/pkg" 2>&1)"; then fail "missing archive accepted"; fi
[[ "$ERR" == *"failed to download"* && "$ERR" != *checksum* ]] || fail "a failed download is reported as something else: $ERR"
[ "$(ls -A "$TMP/inst")" = pkg ] && [ -f "$TMP/inst/pkg/bin/tool" ] || fail "a failed install left files or removed the old version"

# --- job pool: filled by the first holder only, gone with the last
python3 - "$ROOT/lib/jobserver.py" "$TMP" <<'PY' || fail "job pool"
import os, subprocess, sys, time
script, run = sys.argv[1:]
def hold():
    p = subprocess.Popen([sys.executable, script, run, "5"], stdout=subprocess.PIPE, text=True)
    assert p.stdout.readline() == f"ready {p.pid}\n"
    return p
def tokens():
    fd = os.open(run + "/jobs.fifo", os.O_RDWR | os.O_NONBLOCK)
    try: got = os.read(fd, 100)
    except BlockingIOError: got = b""
    os.write(fd, got) if got else None
    os.close(fd)
    return len(got)
a = hold()
assert tokens() == 4, tokens()          # five jobs: one each tool has anyway, and four to take
b = hold()
assert tokens() == 4, "a second build added its own tokens"
a.kill(); a.wait()
assert tokens() == 4, "the pool vanished while a build still uses it"
b.kill(); b.wait()
c = hold()
assert tokens() == 4, "tokens of an earlier session were kept"
c.kill(); c.wait()
# The holder follows its parent, even when that is killed.
shell = subprocess.Popen(["/bin/bash", "-c", f'python3 "{script}" "{run}" 5 & wait'], stdout=subprocess.PIPE, text=True)
pid = int(shell.stdout.readline().split()[1])
shell.kill(); shell.wait()
time.sleep(1.2)
try: os.kill(pid, 0)
except ProcessLookupError: sys.exit(0)
sys.exit("holder outlived winbuild")
PY

echo "PASS: gc.test.sh"
