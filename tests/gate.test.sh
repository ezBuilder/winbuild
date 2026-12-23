#!/usr/bin/env bash
# lib/verify.sh wb_gate + toolchain CRT modes: a build that would not start on a clean PC
# must be rejected, and the default (hybrid) CRT must pass for every arch.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../lib/env.sh
. "$ROOT/lib/env.sh"
# shellcheck source=../lib/cmake.sh
. "$ROOT/lib/cmake.sh"
# shellcheck source=../lib/verify.sh
. "$ROOT/lib/verify.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/wb-gate-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$TMP/src"
cat > "$TMP/src/CMakeLists.txt" <<'CMAKE'
cmake_minimum_required(VERSION 3.14)
project(gate LANGUAGES CXX)
include(CheckCXXSourceCompiles)
check_cxx_source_compiles("
#ifndef ${EXPECT_MACRO}
#error try_compile ran for the wrong architecture
#endif
int main() { return 0; }" TRY_COMPILE_TARGET_OK)
if(NOT TRY_COMPILE_TARGET_OK)
  message(FATAL_ERROR "try_compile did not target ${EXPECT_MACRO}")
endif()
add_library(dep SHARED dep.cpp)
add_executable(app main.cpp)
target_link_libraries(app PRIVATE dep)
file(GLOB PLUG_SRC plug*.cpp)
add_library(plug SHARED ${PLUG_SRC})
target_link_libraries(plug PRIVATE dep)
CMAKE
echo '__declspec(dllexport) int dep() { return 0; }' > "$TMP/src/dep.cpp"
cat > "$TMP/src/main.cpp" <<'CPP'
#include <string>
#include <crtversion.h>
static_assert(_MSC_VER / 100 == 19 && _MSC_VER % 100 == _VC_CRT_MINOR_VERSION, "_MSC_VER does not match the CRT");
__declspec(dllimport) int dep();
int main(int argc, char**) { return dep() + static_cast<int>(std::string(argc, 'a').size()) - argc; }
CPP

cat > "$TMP/src/plug.cpp" <<'CPP'
__declspec(dllimport) int dep();
__declspec(dllexport) int plug() { return dep(); }
CPP

build() { # <arch> <macro> <crt> -> $TMP/<arch>-<crt>/{app.exe,dep.dll}
  local b="$TMP/build-$1-$3" out="$TMP/$1-$3"
  wb_cmake_configure "$TMP/src" "$b" --arch "$1" --crt "$3" -- "-DEXPECT_MACRO=$2" >"$TMP/log" 2>&1 \
    && wb_cmake_build "$b" >>"$TMP/log" 2>&1 || { cat "$TMP/log" >&2; fail "build $1 $3"; }
  mkdir -p "$out"
  cp "$b/app.exe" "$b/dep.dll" "$out/"
}
expect_code() { # <code> <dir> <arch> [flags...]
  local code="$1" out
  shift
  if out="$(wb_gate "$1" --arch "$2" "${@:3}")"; then fail "gate accepted $code case"; fi
  grep -q "$code" <<< "$out" || fail "expected $code, got: $out"
}

# hybrid = no VC++ runtime DLLs (checked by the gate) and a dynamic UCRT.
assert_dynamic_ucrt() {
  local imports
  imports="$("$WINBUILD_LLVM/bin/llvm-readobj" --coff-imports "$1")"
  grep -q 'Name: api-ms-win-crt-' <<< "$imports" || fail "$1 has the UCRT linked statically"
}

build x64 _M_X64 hybrid
build x86 _M_IX86 hybrid
build arm64 _M_ARM64 hybrid
build x64 _M_X64 dynamic
for a in x64 x86 arm64; do
  wb_gate "$TMP/$a-hybrid" --arch "$a" >/dev/null || fail "hybrid $a output rejected"
  assert_dynamic_ucrt "$TMP/$a-hybrid/app.exe"
done

expect_code WB_VCRT_MISSING "$TMP/x64-dynamic" x64
expect_code WB_PE_ARCH_MISMATCH "$TMP/x64-hybrid" arm64
expect_code WB_FLUTTER_FILE_MISSING "$TMP/x64-hybrid" x64 --flutter

# Without --arch, folders for several architectures are fine; mixing them in one is not.
mkdir -p "$TMP/mixed/x64" "$TMP/mixed/arm64" "$TMP/wrong"
cp "$TMP/x64-hybrid/"* "$TMP/mixed/x64/"
cp "$TMP/arm64-hybrid/"* "$TMP/mixed/arm64/"
wb_gate "$TMP/mixed" >/dev/null || fail "folder with one subfolder per architecture rejected"
cp "$TMP/x64-hybrid/app.exe" "$TMP/arm64-hybrid/dep.dll" "$TMP/wrong/"
if out="$(wb_gate "$TMP/wrong")"; then fail "x64 exe with an arm64 DLL accepted"; fi
grep -q "WB_PE_ARCH_MISMATCH app.exe: is x64 but loads dep.dll" <<< "$out" || fail "mixed architectures: $out"

mkdir "$TMP/nodll"
cp "$TMP/x64-hybrid/app.exe" "$TMP/nodll/"
expect_code WB_DLL_MISSING "$TMP/nodll" x64

# A DLL in a subfolder finds its imports next to the exe; without the exe it does not.
mkdir -p "$TMP/sub/plugins"
cp "$TMP/x64-hybrid/"* "$TMP/sub/"
cp "$TMP/build-x64-hybrid/plug.dll" "$TMP/sub/plugins/"
wb_gate "$TMP/sub" --arch x64 >/dev/null || fail "subfolder DLL rejected"
expect_code WB_DLL_MISSING "$TMP/sub/plugins" x64

# combase.dll is part of Windows but has no SDK import library (windows-rs links it directly).
printf 'LIBRARY combase.dll\nEXPORTS\n CoTaskMemFree\n' > "$TMP/combase.def"
"$WINBUILD_LLVM/bin/llvm-lib" /nologo "/def:$TMP/combase.def" /machine:x64 "/out:$TMP/combase.lib"
echo 'extern "C" __declspec(dllimport) void CoTaskMemFree(void*); extern "C" int start() { CoTaskMemFree(0); return 0; }' > "$TMP/com.cpp"
mkdir "$TMP/com"
"$WINBUILD_LLVM/bin/clang-cl" --target=x86_64-pc-windows-msvc /nologo /c "/Fo$TMP/com.obj" -- "$TMP/com.cpp"
"$WINBUILD_LLVM/bin/lld-link" /nologo /entry:start /subsystem:console /nodefaultlib "/out:$TMP/com/com.exe" "$TMP/com.obj" "$TMP/combase.lib"
wb_gate "$TMP/com" --arch x64 >/dev/null || fail "combase.dll treated as missing"

mkdir "$TMP/cut"
head -c 3000 "$TMP/x64-hybrid/app.exe" > "$TMP/cut/app.exe"
expect_code WB_PE_INVALID "$TMP/cut" x64

# Switching the CRT of an existing build dir must not keep objects from the old mode.
wb_cmake_configure "$TMP/src" "$TMP/build-x64-dynamic" --arch x64 --crt hybrid -- -DEXPECT_MACRO=_M_X64 >/dev/null
wb_cmake_build "$TMP/build-x64-dynamic" >/dev/null
mkdir "$TMP/switched"
cp "$TMP/build-x64-dynamic/app.exe" "$TMP/build-x64-dynamic/dep.dll" "$TMP/switched/"
wb_gate "$TMP/switched" --arch x64 >/dev/null || fail "CRT switch left the old runtime linked"
assert_dynamic_ucrt "$TMP/switched/app.exe"

# A source added later must be picked up although CMakeLists.txt did not change.
echo '__declspec(dllexport) int added_later() { return 1; }' > "$TMP/src/plug2.cpp"
build x64 _M_X64 hybrid
"$WINBUILD_LLVM/bin/llvm-readobj" --coff-exports "$TMP/build-x64-hybrid/plug.dll" | grep -q added_later \
  || fail "new source matched by file(GLOB) was not built"

echo "PASS: gate.test.sh"
