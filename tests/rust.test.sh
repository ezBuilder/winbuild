#!/usr/bin/env bash
# Smoke & regression test for lib/rust.sh (wb_cargo).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/env.sh
. "$ROOT/lib/env.sh"
# shellcheck source=../lib/rust.sh
. "$ROOT/lib/rust.sh"

TMP_CRATE="$(mktemp -d "${TMPDIR:-/tmp}/wb-rust-test.XXXXXX")"
TMP_TD=""
TD=""
cleanup() {
  rm -rf "$TMP_CRATE"
  [ -z "$TMP_TD" ] || rm -rf "$TMP_TD"
  [ -z "$TD" ] || rm -rf "$TD"
}
trap cleanup EXIT

# 1. Build a static library for x64 and arm64
HOST_CRATE="$TMP_CRATE/lib-crate"
mkdir -p "$HOST_CRATE/src"
printf '[package]\nname = "wb_smoke_lib"\nversion = "0.1.0"\nedition = "2021"\n[lib]\ncrate-type = ["staticlib"]\n[workspace]\n' > "$HOST_CRATE/Cargo.toml"
printf '#[no_mangle]\npub extern "C" fn wb_answer() -> i32 { 42 }\n' > "$HOST_CRATE/src/lib.rs"
TD="$(wb_cargo_target_dir "$HOST_CRATE")"
case "$TD" in
  "$WINBUILD_CACHE/cargo/"*) ;;
  *) echo "FAIL: target dir not under WINBUILD_CACHE/cargo: $TD" >&2; exit 1 ;;
esac

wb_cargo "$HOST_CRATE" --arch x64 build --release
X64_LIB="$TD/x86_64-pc-windows-msvc/release/wb_smoke_lib.lib"
[ -s "$X64_LIB" ] || { echo "FAIL: missing x64 staticlib: $X64_LIB" >&2; exit 1; }
X64_HDR="$("$WINBUILD_LLVM/bin/llvm-readobj" --file-headers "$X64_LIB" 2>/dev/null | head -n 20 || true)"
grep -q "IMAGE_FILE_MACHINE_AMD64" <<< "$X64_HDR" \
  || { echo "FAIL: x64 lib is not IMAGE_FILE_MACHINE_AMD64" >&2; exit 1; }

wb_cargo "$HOST_CRATE" --arch arm64 build --release
ARM64_LIB="$TD/aarch64-pc-windows-msvc/release/wb_smoke_lib.lib"
[ -s "$ARM64_LIB" ] || { echo "FAIL: missing arm64 staticlib: $ARM64_LIB" >&2; exit 1; }
ARM64_HDR="$("$WINBUILD_LLVM/bin/llvm-readobj" --file-headers "$ARM64_LIB" 2>/dev/null | head -n 20 || true)"
grep -q "IMAGE_FILE_MACHINE_ARM64" <<< "$ARM64_HDR" \
  || { echo "FAIL: arm64 lib is not IMAGE_FILE_MACHINE_ARM64" >&2; exit 1; }

# 2. Second build must be incremental (no Compiling lines)
OUT_INC="$(wb_cargo "$HOST_CRATE" --arch x64 build --release 2>&1)"
if grep -q "Compiling " <<< "$OUT_INC"; then
  echo "FAIL: second x64 build was not incremental:" >&2
  printf '%s\n' "$OUT_INC" >&2
  exit 1
fi

# 3. Verify PE32+ .exe generation for both x64 and arm64 (links with lld-link + winsysroot)
mkdir -p "$TMP_CRATE/src"
cat > "$TMP_CRATE/Cargo.toml" <<'EOF'
[package]
name = "wb_smoke_exe"
version = "0.1.0"
edition = "2021"
EOF
cat > "$TMP_CRATE/src/main.rs" <<'EOF'
fn main() {
    println!("winbuild-ok");
}
EOF

TMP_TD="$(wb_cargo_target_dir "$TMP_CRATE")"

wb_cargo "$TMP_CRATE" --arch x64 build --release
X64_EXE="$TMP_TD/x86_64-pc-windows-msvc/release/wb_smoke_exe.exe"
[ -s "$X64_EXE" ] || { echo "FAIL: missing x64 exe: $X64_EXE" >&2; exit 1; }
file "$X64_EXE" | grep -q "PE32+ executable.*x86-64" \
  || { echo "FAIL: unexpected x64 exe format: $(file "$X64_EXE")" >&2; exit 1; }

wb_cargo "$TMP_CRATE" --arch arm64 build --release
ARM64_EXE="$TMP_TD/aarch64-pc-windows-msvc/release/wb_smoke_exe.exe"
[ -s "$ARM64_EXE" ] || { echo "FAIL: missing arm64 exe: $ARM64_EXE" >&2; exit 1; }
file "$ARM64_EXE" | grep -q "PE32+ executable" \
  || { echo "FAIL: arm64 exe is not PE32+: $(file "$ARM64_EXE")" >&2; exit 1; }
ARM64_EXE_HDR="$("$WINBUILD_LLVM/bin/llvm-readobj" --file-headers "$ARM64_EXE" 2>/dev/null || true)"
grep -q "IMAGE_FILE_MACHINE_ARM64" <<< "$ARM64_EXE_HDR" \
  || { echo "FAIL: arm64 exe machine is not ARM64" >&2; exit 1; }

# 4. An inherited RUSTFLAGS must not drop /winsysroot (cargo would ignore our target flags)
touch "$TMP_CRATE/src/main.rs"
RUSTFLAGS="-Cdebug-assertions=on" wb_cargo "$TMP_CRATE" --arch x64 rustc --release -- --print link-args >"$TMP_CRATE/args" 2>&1 \
  || { echo "FAIL: build with inherited RUSTFLAGS failed:" >&2; cat "$TMP_CRATE/args" >&2; exit 1; }
grep -q "/winsysroot:" "$TMP_CRATE/args" || { echo "FAIL: /winsysroot missing with inherited RUSTFLAGS" >&2; exit 1; }

# 5. A changed sysroot must relink images even though cargo sees no changed input
wb_cargo "$TMP_CRATE" --arch x64 build --release >/dev/null 2>&1
if wb_cargo "$TMP_CRATE" --arch x64 build --release 2>&1 | grep "Compiling " >&2; then
  echo "FAIL: build is not up to date before the sysroot check" >&2
  exit 1
fi
echo "stale" > "$TMP_TD/.wb-sysroot"
BUNDLED="$TMP_TD/x86_64-pc-windows-msvc/release/deps/from_build_script.dll"
echo dll > "$BUNDLED"
REBUILD="$(wb_cargo "$TMP_CRATE" --arch x64 build --release 2>&1)"
grep -q "Compiling wb_smoke_exe" <<< "$REBUILD" \
  || { echo "FAIL: exe was not relinked after a sysroot change" >&2; exit 1; }
[ -s "$X64_EXE" ] || { echo "FAIL: exe missing after relink" >&2; exit 1; }
[ -f "$BUNDLED" ] || { echo "FAIL: a DLL placed by a build script was deleted" >&2; exit 1; }

# 6. A build script may pass cargo's job pool on to macOS's make 3.81, and an explicit -j wins.
cat > "$TMP_CRATE/build.rs" <<'EOF2'
fn main() {
    let mut make = std::process::Command::new("/usr/bin/make");
    if let Ok(flags) = std::env::var("CARGO_MAKEFLAGS") {
        make.env("MAKEFLAGS", flags);
    }
    assert!(make.args(["-f", "-"]).stdin(std::process::Stdio::null()).arg("-v").status().unwrap().success());
}
EOF2
mkdir -p "$TMP_CRATE/run"
python3 "$ROOT/lib/jobserver.py" "$TMP_CRATE/run" 3 > /dev/null &
JOBS_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -p "$TMP_CRATE/run/jobs.fifo" ] && break; sleep 0.2; done
export WB_JOBSERVER="$TMP_CRATE/run/jobs.fifo"
wb_cargo "$TMP_CRATE" --arch x64 build --release > "$TMP_CRATE/args" 2>&1 \
  || { echo "FAIL: make under cargo cannot use the job pool:" >&2; cat "$TMP_CRATE/args" >&2; exit 1; }
touch "$TMP_CRATE/src/main.rs"
wb_cargo "$TMP_CRATE" --arch x64 build --release -j 1 2>&1 | tee "$TMP_CRATE/args" >&2
if grep -q "ignoring the" "$TMP_CRATE/args"; then echo "FAIL: -j was ignored" >&2; exit 1; fi
unset WB_JOBSERVER
kill "$JOBS_PID"
rm "$TMP_CRATE/build.rs"

# 7. Korean text in a resource script reaches the program when a build script runs llvm-rc, as
# winresource and embed-resource do; the real llvm-rc drops CP949 text without an error
cat > "$TMP_CRATE/build.rs" <<'EOF2'
fn main() {
    let res = std::path::PathBuf::from(std::env::var("OUT_DIR").unwrap()).join("app.res");
    let run = std::process::Command::new("llvm-rc").arg(format!("/fo{}", res.display())).args(["/C", "65001", "--", "app.rc"]).status();
    assert!(run.unwrap().success());
    println!("cargo:rustc-link-arg-bins={}", res.display());
}
EOF2
printf '#pragma code_page(949)\nSTRINGTABLE\nBEGIN\n 1 "한글 문자열"\nEND\n' | iconv -f UTF-8 -t CP949 > "$TMP_CRATE/app.rc"
wb_cargo "$TMP_CRATE" --arch x64 build --release
python3 - "$TMP_TD"/x86_64-pc-windows-msvc/release/*.exe <<'PY' || { echo "FAIL: the Korean text of app.rc is not in the program" >&2; exit 1; }
import sys
sys.exit("한글 문자열".encode("utf-16le") not in open(sys.argv[1], "rb").read())
PY
rm "$TMP_CRATE/build.rs"

# 8. Homebrew's rust knows no Windows targets. The cargo next to rustup is used even if it comes later.
mkdir -p "$TMP_CRATE/other-rust"
printf '#!/bin/sh\necho "error: wrong $(basename "$0")" >&2\nexit 1\n' | tee "$TMP_CRATE/other-rust/cargo" > "$TMP_CRATE/other-rust/rustc"
chmod +x "$TMP_CRATE/other-rust/"*
PATH="$TMP_CRATE/other-rust:$PATH" wb_cargo "$TMP_CRATE" --arch x64 build --release \
  || { echo "FAIL: another cargo on PATH was used instead of rustup's" >&2; exit 1; }

# 9. Unknown arch must fail
if wb_cargo "$TMP_CRATE" --arch mips build 2>/dev/null; then
  echo "FAIL: unknown arch should have failed" >&2
  exit 1
fi

echo "PASS: rust.test.sh (host x64/arm64 lib + incremental + PE32+ x64/arm64 exe)"
