# winbuild toolchain doctor module. Source this after lib/env.sh.
# Usage:
#   wb_doctor
#
# Prints a table of toolchain components (status, version, path) and returns:
#   0 when every required component is present and ready; Wine is not required where it cannot run
#   1 when one or more components are missing or incomplete

WINBUILD_LLVM_TOOLS=(clang-cl lld-link llvm-lib llvm-rc llvm-mt llvm-readobj clang-scan-deps llvm-nm)
# The part of an LLVM release that builds use: the tools above (CMake runs clang-scan-deps for
# every C++20 target and llvm-nm to export symbols), what they are links to, their GNU-style
# names for build scripts, the MASM assembler, and clang's own headers.
WINBUILD_LLVM_FILES=(
  'bin/clang-[0-9]*' bin/clang bin/clang++ bin/clang-cl bin/lld bin/lld-link
  bin/llvm-ar bin/llvm-lib bin/llvm-ranlib bin/llvm-dlltool bin/llvm-rc bin/llvm-windres
  bin/llvm-mt bin/llvm-ml bin/llvm-ml64 bin/llvm-readobj bin/clang-scan-deps bin/llvm-nm 'lib/clang/*/include'
)
WINBUILD_WINDOWS_ARCHES=(x64 x86 arm64)
WINBUILD_RUSTUP_TARGETS=(x86_64-pc-windows-msvc i686-pc-windows-msvc aarch64-pc-windows-msvc)

_wb_llvm_missing() {
  local tool
  local -a missing=()
  for tool in "${WINBUILD_LLVM_TOOLS[@]}"; do
    if [ ! -x "$WINBUILD_LLVM/bin/$tool" ]; then
      missing+=("$tool")
    fi
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    printf '%s\n' "${missing[*]}"
    return 1
  fi
  return 0
}

_wb_llvm_version() {
  "$WINBUILD_LLVM/bin/clang-cl" --version 2>/dev/null \
    | sed -nE '1{s/.*clang version ([^ ]+).*/\1/;p;}'
}

_wb_first_subdir() {
  local base="$1" d
  [ -d "$base" ] || return 1
  for d in "$base"/*; do
    if [ -d "$d" ]; then
      printf '%s\n' "$d"
      return 0
    fi
  done
  return 1
}

_wb_dir_nonempty() {
  local dir="$1"
  [ -d "$dir" ] || return 1
  [ -n "$(find -H "$dir" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]
}

_wb_sysroot_info() {
  local msvc_dir sdk_inc_dir sdk_lib_dir
  local msvc_ver sdk_ver arch
  local -a missing=()

  msvc_dir="$(_wb_first_subdir "$WINBUILD_SYSROOT/VC/Tools/MSVC" || true)"
  sdk_inc_dir="$(_wb_first_subdir "$WINBUILD_SYSROOT/Windows Kits/10/Include" || true)"
  sdk_lib_dir="$(_wb_first_subdir "$WINBUILD_SYSROOT/Windows Kits/10/Lib" || true)"

  [ -n "$msvc_dir" ] || missing+=("crt")
  [ -n "$sdk_inc_dir" ] || missing+=("sdk-include")
  [ -n "$sdk_lib_dir" ] || missing+=("sdk-lib")

  if [ -n "$msvc_dir" ] && [ -n "$sdk_lib_dir" ]; then
    for arch in "${WINBUILD_WINDOWS_ARCHES[@]}"; do
      _wb_dir_nonempty "$msvc_dir/lib/$arch" || missing+=("crt:$arch")
      _wb_dir_nonempty "$sdk_lib_dir/um/$arch" || missing+=("sdk-um:$arch")
      _wb_dir_nonempty "$sdk_lib_dir/ucrt/$arch" || missing+=("sdk-ucrt:$arch")
    done
  fi

  if [ "${#missing[@]}" -gt 0 ]; then
    printf 'missing:%s\n' "$(IFS=,; printf '%s' "${missing[*]}")"
    return 1
  fi

  msvc_ver="$(basename "$msvc_dir")"
  sdk_ver="$(basename "$sdk_lib_dir")"
  printf 'CRT=%s SDK=%s\n' "$msvc_ver" "$sdk_ver"
  return 0
}

# UCRT version pinned in toolchain/ucrt.lock.
_wb_ucrt_pinned() { sed -n 's/^# Serviced UCRT \([0-9.]*\).*/\1/p' "$WINBUILD_ROOT/toolchain/ucrt.lock"; }

# Succeeds when the sysroot has the pinned UCRT. xwin's own (older) UCRT lacks corecrt_math.h;
# checking a file as well as the stamp also catches a re-splat over a replaced sysroot.
_wb_ucrt_info() {
  local inc
  inc="$(_wb_first_subdir "$WINBUILD_SYSROOT/Windows Kits/10/Include" || true)"
  if [ -z "$inc" ] || [ ! -d "$inc/ucrt" ]; then
    echo "missing"
    return 1
  fi
  if [ ! -f "$inc/ucrt/corecrt_math.h" ] || [ "$(cat "$WINBUILD_SYSROOT/.wb-ucrt" 2>/dev/null)" != "$(_wb_ucrt_pinned)" ]; then
    echo "outdated (xwin)"
    return 1
  fi
  cat "$WINBUILD_SYSROOT/.wb-ucrt"
}

_wb_wine_ready() {
  [ -x "$WINBUILD_WINE_BIN/wine" ]
}

_wb_wineprefix_ready() {
  [ -f "$WINEPREFIX/system.reg" ]
}

_wb_rustup_missing_targets() {
  local rustup_bin="$1" installed target
  local -a missing=()
  installed="$("$rustup_bin" target list --installed 2>/dev/null || true)"
  for target in "${WINBUILD_RUSTUP_TARGETS[@]}"; do
    if ! grep -qx -- "$target" <<< "$installed"; then
      missing+=("$target")
    fi
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    printf '%s\n' "${missing[*]}"
    return 1
  fi
  return 0
}

# Print one table row, count it when a required component is missing, and record it for --json.
# Usage: _wb_doctor_row <component> <OK|MISSING|NONE|BLOCKED> <detail> <path>
_wb_doctor_row() {
  printf '%-16s %-8s %-30s %s\n' "$1" "$2" "$3" "$4"
  [ "$2" != MISSING ] || missing_count=$((missing_count + 1))
  [ "$2" != BLOCKED ] || blocked_count=$((blocked_count + 1))
  [ -z "${WB_DOCTOR_ROWS:-}" ] || printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >> "$WB_DOCTOR_ROWS"
}

# Row for a tool found by name. Usage: _wb_doctor_tool <name> <status when absent> [version args...]
_wb_doctor_tool() {
  local name="$1" absent="$2" bin ver=""
  shift 2
  if bin="$(wb_find_bin "$name")"; then
    [ "$#" -eq 0 ] || ver="$("$bin" "$@" 2>&1 | sed -nE '1{s/^[^0-9]*([0-9][^,[:space:]]*).*/\1/;p;}')"
    _wb_doctor_row "$name" OK "${ver:-found}" "$bin"
  else
    _wb_doctor_row "$name" "$absent" "-" "-"
  fi
}

# Is the AOT compiler of the default Flutter SDK built for macOS (winbuild gen-snapshot)?
_wb_doctor_gen_snapshot() {
  local root arch bin="" found=""
  # shellcheck source=./flutter_sdk.sh
  . "$WINBUILD_ROOT/lib/flutter_sdk.sh"
  root="$(wb_flutter_root "" 2>/dev/null)" || return 0
  if [ "${WINBUILD_GEN_SNAPSHOT:-}" = wine ]; then
    _wb_doctor_row gen-snapshot NONE "WINBUILD_GEN_SNAPSHOT=wine is set" "-"
    return 0
  fi
  for arch in x64 arm64; do
    bin="$(wb_gen_snapshot_path "$root" "$arch")" || continue
    found="$found${found:+,}$arch"
    _wb_gs_compared "$root" "$arch" || found="$found(unchecked)"
  done
  if [ -n "$found" ]; then
    _wb_doctor_row gen-snapshot OK "$found; no Wine for Flutter" "$WINBUILD_HOME/gen_snapshot"
  else
    _wb_doctor_row gen-snapshot NONE "Flutter uses Wine" "run: winbuild gen-snapshot"
  fi
}

# NSIS is only needed for projects with a .nsi script, and needs no Wine.
_wb_doctor_nsis() {
  local bin ver
  # shellcheck source=./nsis.sh
  . "$WINBUILD_ROOT/lib/nsis.sh"
  if ! bin="$(wb_find_bin makensis)"; then
    _wb_doctor_row makensis NONE "-" "run: brew install makensis"
  elif ver="$(wb_nsis_run -VERSION 2>/dev/null)"; then
    _wb_doctor_row makensis OK "${ver#v}" "$bin"
  else
    _wb_doctor_row makensis NONE "installed but does not start" "$bin"
  fi
}

wb_doctor() {
  local missing_count=0 blocked_count=0 miss ver rustup_bin no_rosetta=0 sandboxed=0 wine_can_run=1
  local without_wine="no Inno Setup, nor Flutter without gen-snapshot"
  printf '%-16s %-8s %-30s %s\n' "COMPONENT" "STATUS" "VERSION/DETAIL" "PATH"

  if miss="$(_wb_llvm_missing)"; then
    _wb_doctor_row llvm OK "$(_wb_llvm_version)" "$WINBUILD_LLVM/bin"
  else
    _wb_doctor_row llvm MISSING "missing:$miss" "$WINBUILD_LLVM/bin"
  fi
  if ver="$(_wb_sysroot_info)"; then
    _wb_doctor_row winsysroot OK "$ver" "$WINBUILD_SYSROOT"
  else
    _wb_doctor_row winsysroot MISSING "$ver" "$WINBUILD_SYSROOT"
  fi
  if ver="$(_wb_ucrt_info)"; then
    _wb_doctor_row ucrt OK "$ver" "$WINBUILD_SYSROOT/Windows Kits/10"
  else
    _wb_doctor_row ucrt MISSING "$ver" "$WINBUILD_SYSROOT/Windows Kits/10"
  fi

  wb_x86_runs || { no_rosetta=1; wine_can_run=0; }
  wb_sandbox_allows_wine || { sandboxed=1; wine_can_run=0; }
  if _wb_wine_ready; then
    if ver="$(wb_wine_version)"; then
      _wb_doctor_row wine OK "$ver" "$WINBUILD_WINE_BIN/wine"
    else
      wine_can_run=0
      _wb_doctor_row wine BLOCKED "does not start: $without_wine" "$WINBUILD_WINE_BIN/wine"
    fi
  elif [ "$wine_can_run" -eq 0 ]; then
    _wb_doctor_row wine BLOCKED "cannot run here: $without_wine" "-"
  else
    _wb_doctor_row wine MISSING "-" "$WINBUILD_WINE_BIN/wine"
  fi
  if _wb_wineprefix_ready; then
    _wb_doctor_row wineprefix OK initialized "$WINEPREFIX"
  elif [ "$wine_can_run" -eq 0 ]; then
    _wb_doctor_row wineprefix NONE "of no use without Wine" "$WINEPREFIX"
  else
    _wb_doctor_row wineprefix MISSING uninitialized "$WINEPREFIX"
  fi
  # Inno Setup needs both of these at run time, however complete the install is, and so does
  # Flutter until gen-snapshot below is OK.
  if [ "$sandboxed" -eq 0 ]; then
    _wb_doctor_row wine-sandbox OK "Wine may start here" "-"
  else
    _wb_doctor_row wine-sandbox BLOCKED "run Inno builds outside, and Flutter builds unless gen-snapshot is OK" "-"
  fi
  if [ "$no_rosetta" -ne 0 ]; then
    _wb_doctor_row rosetta BLOCKED "up to macOS 27: softwareupdate --install-rosetta" "-"
  else
    _wb_doctor_row rosetta OK "macOS 27 is the last release" "-"
  fi

  rustup_bin="$(wb_find_bin rustup || true)"
  if [ -z "$rustup_bin" ]; then
    _wb_doctor_row rustup-targets MISSING "rustup not found" "-"
  elif miss="$(_wb_rustup_missing_targets "$rustup_bin")"; then
    _wb_doctor_row rustup-targets OK "x64,x86,arm64" "$rustup_bin"
  else
    _wb_doctor_row rustup-targets MISSING "missing:$miss" "$rustup_bin"
  fi
  _wb_doctor_tool xwin MISSING --version
  _wb_doctor_tool osslsigncode MISSING --version
  _wb_doctor_tool cmake MISSING --version
  _wb_doctor_tool ninja MISSING --version
  # Only needed for projects that use them.
  _wb_doctor_tool flutter NONE
  _wb_doctor_gen_snapshot
  _wb_doctor_tool dotnet NONE
  _wb_doctor_nsis

  if [ "$missing_count" -eq 0 ]; then
    if [ "$blocked_count" -eq 0 ]; then
      echo "doctor: all ok"
    else
      echo "doctor: everything that can run here is installed, but $blocked_count BLOCKED: Inno Setup builds will not work here, nor Flutter builds without gen-snapshot"
    fi
    return 0
  fi
  echo "doctor: $missing_count missing (run: winbuild bootstrap; cmake and ninja: brew install cmake ninja)"
  return 1
}
