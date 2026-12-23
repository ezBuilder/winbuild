#!/usr/bin/env bash
# toolchain/clang-cl.cmake + lib/cmake.sh: rejects unknown architectures, builds an exe, DLL,
# .rc, and manifest, and leaves nothing to do on an unchanged rebuild.
# The Flutter runner and plugins are covered by tests/flutter.test.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/env.sh
. "$ROOT/lib/env.sh"
# shellcheck source=../lib/cmake.sh
. "$ROOT/lib/cmake.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/wb-cmake-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

assert_pe64() {
  local bin="$1"
  [ -s "$bin" ] || { echo "missing or empty binary: $bin" >&2; exit 1; }
  local hdr
  hdr="$(llvm-readobj --file-headers "$bin")"
  grep -q 'Format: COFF-x86-64' <<< "$hdr" || {
    echo "expected COFF-x86-64 in $bin" >&2
    exit 1
  }
  grep -q 'IMAGE_FILE_MACHINE_AMD64' <<< "$hdr" || {
    echo "expected IMAGE_FILE_MACHINE_AMD64 in $bin" >&2
    exit 1
  }
  grep -q 'Magic: 0x20B' <<< "$hdr" || {
    echo "expected PE32+ (Magic: 0x20B) in $bin" >&2
    exit 1
  }
}

assert_import() {
  local bin="$1" pattern="$2"
  local imports
  imports="$(llvm-readobj --coff-imports "$bin" | awk '/^[[:space:]]*Name:/{print $2}')"
  grep -qiE "$pattern" <<< "$imports" || {
    echo "missing import matching '$pattern' in $bin" >&2
    printf '%s\n' "$imports" >&2
    exit 1
  }
}

assert_no_vcrt() {
  if llvm-readobj --coff-imports "$1" | grep -qiE 'Name: (VCRUNTIME|MSVCP)'; then
    echo "$1 needs the VC++ redistributable" >&2
    exit 1
  fi
}

# 1. Reject unsupported architectures
if wb_cmake_configure "$TMP" "$TMP/bad-cmake" --arch mips 2>/dev/null; then
  echo "expected wb_cmake_configure to reject unsupported arch" >&2
  exit 1
fi

# 2. Minimal standalone CMake project (C++ exe + DLL + RC + manifest)
SMOKE_SRC="$TMP/smoke-src"
SMOKE_BLD="$TMP/smoke-bld"
mkdir -p "$SMOKE_SRC"
cat > "$SMOKE_SRC/CMakeLists.txt" <<'EOF'
cmake_minimum_required(VERSION 3.14)
project(wb_smoke LANGUAGES CXX)
add_library(smoke_lib SHARED lib.cpp)
add_executable(smoke_app WIN32 main.cpp app.rc app.exe.manifest)
target_link_libraries(smoke_app PRIVATE smoke_lib)
EOF
cat > "$SMOKE_SRC/lib.cpp" <<'EOF'
#include <windows.h>
extern "C" __declspec(dllexport) int wb_answer() { return 42; }
EOF
cat > "$SMOKE_SRC/main.cpp" <<'EOF'
#include <windows.h>
extern "C" __declspec(dllimport) int wb_answer();
int WINAPI wWinMain(HINSTANCE, HINSTANCE, PWSTR, int) { return wb_answer() - 42; }
EOF
cat > "$SMOKE_SRC/app.rc" <<'EOF'
#include "winres.h"
LANGUAGE LANG_ENGLISH, SUBLANG_ENGLISH_US
1 VERSIONINFO
 FILEVERSION 1,0,0,0
BEGIN
  BLOCK "StringFileInfo"
  BEGIN
    BLOCK "040904e4"
    BEGIN
      VALUE "ProductName", "wb_smoke\0"
    END
  END
END
EOF
cat > "$SMOKE_SRC/app.exe.manifest" <<'EOF'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">
  <application xmlns="urn:schemas-microsoft-com:asm.v3">
    <windowsSettings>
      <dpiAwareness xmlns="http://schemas.microsoft.com/SMI/2016/WindowsSettings">PerMonitorV2</dpiAwareness>
    </windowsSettings>
  </application>
</assembly>
EOF

wb_cmake_configure "$SMOKE_SRC" "$SMOKE_BLD" --arch x64 --config Release
wb_cmake_build "$SMOKE_BLD"

assert_pe64 "$SMOKE_BLD/smoke_app.exe"
assert_pe64 "$SMOKE_BLD/smoke_lib.dll"
assert_import "$SMOKE_BLD/smoke_app.exe" '^smoke_lib\.dll$'
assert_no_vcrt "$SMOKE_BLD/smoke_app.exe"
assert_import "$SMOKE_BLD/smoke_app.exe" '^api-ms-win-crt-'

SMOKE_INC="$(wb_cmake_build "$SMOKE_BLD" 2>&1)"
grep -q 'no work to do' <<< "$SMOKE_INC" || {
  echo "expected incremental no-op on standalone cmake rebuild, got: $SMOKE_INC" >&2
  exit 1
}

# 3. Everything CMake itself runs has to be in the installed part of LLVM: clang-scan-deps for
#    C++20, llvm-nm and llvm-lib for exports and LTO, llvm-ml for assembler sources.
cat > "$SMOKE_SRC/CMakeLists.txt" <<'EOF'
cmake_minimum_required(VERSION 3.28)
project(wb_tools LANGUAGES CXX ASM_MASM)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_WINDOWS_EXPORT_ALL_SYMBOLS ON)
set(CMAKE_INTERPROCEDURAL_OPTIMIZATION ON)
add_library(part STATIC part.cpp)
add_library(shared SHARED shared.cpp add.asm)
target_link_libraries(shared PRIVATE part)
add_executable(mod mod.cpp)
target_sources(mod PRIVATE FILE_SET CXX_MODULES FILES answer.ixx)
EOF
echo 'int part() { return 1; }' > "$SMOKE_SRC/part.cpp"
printf 'int part(); extern "C" int add(int, int);\nint shared() { return add(part(), 1); }\n' > "$SMOKE_SRC/shared.cpp"
printf '.code\nadd PROC\nlea eax, [rcx+rdx]\nret\nadd ENDP\nEND\n' > "$SMOKE_SRC/add.asm"
printf 'export module answer;\nexport int answer() { return 42; }\n' > "$SMOKE_SRC/answer.ixx"
printf 'import answer;\nint main() { return answer() - 42; }\n' > "$SMOKE_SRC/mod.cpp"
wb_cmake_configure "$SMOKE_SRC" "$TMP/tools-bld" --arch x64 --config Release
wb_cmake_build "$TMP/tools-bld"
assert_pe64 "$TMP/tools-bld/mod.exe"
llvm-readobj --coff-exports "$TMP/tools-bld/shared.dll" > "$TMP/exports"
grep -q 'Name: ?shared@@YAHXZ' "$TMP/exports" || { echo "symbols were not exported" >&2; exit 1; }

echo "PASS: cmake.test.sh"
