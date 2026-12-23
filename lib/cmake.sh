# winbuild CMake + Ninja cross-compilation helpers. Source this; never execute.
#
# Functions:
#   wb_cmake_configure <src-dir> <build-dir> [--arch x64|x86|arm64] [--config Release|Debug|Profile] [--crt hybrid|dynamic|static] [-- <cmake args...>]
#   wb_cmake_build <build-dir> [--target <name>]... [--jobs <N>] [-- <build args...>]

if ! declare -F wb_triple >/dev/null 2>&1; then
  # shellcheck source=./env.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)/env.sh"
fi

_wb_cmake_ensure_tools() {
  local toolchain_file="$WINBUILD_ROOT/toolchain/clang-cl.cmake"
  if ! command -v cmake >/dev/null 2>&1; then
    echo "winbuild: cmake not found in PATH" >&2
    return 1
  fi
  if ! command -v ninja >/dev/null 2>&1; then
    echo "winbuild: ninja not found in PATH" >&2
    return 1
  fi
  if [ ! -f "$toolchain_file" ]; then
    echo "winbuild: toolchain file not found: $toolchain_file" >&2
    return 1
  fi
  if [ ! -x "$WINBUILD_LLVM/bin/clang-cl" ]; then
    echo "winbuild: clang-cl not found at $WINBUILD_LLVM/bin/clang-cl" >&2
    return 1
  fi
  if [ ! -d "$WINBUILD_SYSROOT" ]; then
    echo "winbuild: Windows sysroot not found at $WINBUILD_SYSROOT" >&2
    return 1
  fi
}

# Everything that must invalidate a configured build dir: CMake only applies *_INIT flags
# once, and neither CMake nor Ninja notices a new toolchain file, resource compiler, CRT mode, or sysroot.
_wb_cmake_fingerprint() {
  cat "$WINBUILD_ROOT/toolchain/clang-cl.cmake" "$WINBUILD_ROOT/lib/rc.py" | shasum -a 256 | cut -d' ' -f1
  wb_sysroot_id
  readlink "$WINBUILD_LLVM" 2>/dev/null || printf '%s\n' "$WINBUILD_LLVM"
  printf '%s\n' "$@"
}

# True when <build-dir> was configured with exactly these inputs.
# Usage: _wb_cmake_is_configured <build-dir> <fingerprint>
_wb_cmake_is_configured() {
  [ -f "$1/build.ninja" ] && [ -f "$1/.wb-configure" ] && [ "$(cat "$1/.wb-configure")" = "$2" ]
}

wb_cmake_configure() {
  if [ "$#" -lt 2 ]; then
    echo "usage: wb_cmake_configure <src-dir> <build-dir> [--arch x64|x86|arm64] [--config Release|Debug|Profile] [--crt hybrid|dynamic|static] [-- <cmake args...>]" >&2
    return 2
  fi

  local src_dir="$1" build_dir="$2"
  shift 2

  if [ ! -d "$src_dir" ]; then
    echo "winbuild: CMake source directory not found: $src_dir" >&2
    return 1
  fi
  src_dir="$(cd "$src_dir" && pwd)"

  local arch="x64"
  local config="Release"
  local crt="${WINBUILD_CRT:-hybrid}"
  local -a extra_args=()

  # Support optional positional arch as 3rd argument when it does not start with '-'.
  if [ "$#" -gt 0 ] && [[ "$1" != -* ]]; then
    arch="$1"
    shift
  fi

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --arch)
        [ "$#" -ge 2 ] || { echo "winbuild: --arch requires a value" >&2; return 2; }
        arch="$2"
        shift 2
        ;;
      --arch=*)
        arch="${1#--arch=}"
        shift
        ;;
      --config|--build-type)
        [ "$#" -ge 2 ] || { echo "winbuild: $1 requires a value" >&2; return 2; }
        config="$2"
        shift 2
        ;;
      --config=*|--build-type=*)
        config="${1#*=}"
        shift
        ;;
      --crt)
        [ "$#" -ge 2 ] || { echo "winbuild: --crt requires a value" >&2; return 2; }
        crt="$2"
        shift 2
        ;;
      --crt=*)
        crt="${1#--crt=}"
        shift
        ;;
      --)
        shift
        if [ "$#" -gt 0 ]; then extra_args+=("$@"); fi
        break
        ;;
      *)
        extra_args+=("$1")
        shift
        ;;
    esac
  done

  wb_triple "$arch" >/dev/null || { echo "winbuild: unknown arch '$arch'" >&2; return 1; }
  case "$crt" in
    hybrid|dynamic|static) ;;
    *) echo "winbuild: unknown CRT mode '$crt' (expected hybrid, dynamic, or static)" >&2; return 2 ;;
  esac
  _wb_cmake_ensure_tools || return 1

  mkdir -p "$build_dir" || return 1
  build_dir="$(cd "$build_dir" && pwd)"

  local toolchain_file="$WINBUILD_ROOT/toolchain/clang-cl.cmake"
  local -a cmd=(
    cmake
    -S "$src_dir"
    -B "$build_dir"
    -G Ninja
    "-DCMAKE_TOOLCHAIN_FILE=$toolchain_file"
    "-DWINBUILD_ARCH=$arch"
    "-DWINBUILD_LLVM=$WINBUILD_LLVM"
    "-DWINBUILD_SYSROOT=$WINBUILD_SYSROOT"
    "-DCMAKE_BUILD_TYPE=$config"
    "-DWINBUILD_CRT=$crt"
    -DCMAKE_POLICY_DEFAULT_CMP0091=NEW
  )
  if [ "${#extra_args[@]}" -gt 0 ]; then
    cmd+=("${extra_args[@]}")
  fi

  local fingerprint
  fingerprint="$(_wb_cmake_fingerprint "${cmd[@]}")" || return 1
  # Same inputs: a plain re-run still picks up new files matched by file(GLOB).
  if _wb_cmake_is_configured "$build_dir" "$fingerprint"; then
    "${cmd[@]}"
    return
  fi
  rm -f "$build_dir/.wb-configure"
  if [ -f "$build_dir/CMakeCache.txt" ]; then
    # Reconfiguring in place would keep the old flags and leave binaries linked to the old CRT.
    "${cmd[@]}" --fresh || return 1
    cmake --build "$build_dir" --target clean || return 1
  else
    "${cmd[@]}" || return 1
  fi
  printf '%s\n' "$fingerprint" > "$build_dir/.wb-configure"
}

wb_cmake_build() {
  if [ "$#" -lt 1 ]; then
    echo "usage: wb_cmake_build <build-dir> [--target <name>]... [--jobs <N>] [-- <build args...>]" >&2
    return 2
  fi

  local build_dir="$1"
  shift

  if [ ! -d "$build_dir" ]; then
    echo "winbuild: CMake build directory not found: $build_dir" >&2
    return 1
  fi
  build_dir="$(cd "$build_dir" && pwd)"

  if ! command -v cmake >/dev/null 2>&1; then
    echo "winbuild: cmake not found in PATH" >&2
    return 1
  fi

  local -a targets=()
  local jobs=""
  local -a extra_args=()

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --target|-t)
        [ "$#" -ge 2 ] || { echo "winbuild: $1 requires a value" >&2; return 2; }
        targets+=("$2")
        shift 2
        ;;
      --target=*)
        targets+=("${1#--target=}")
        shift
        ;;
      --jobs|-j)
        [ "$#" -ge 2 ] || { echo "winbuild: $1 requires a value" >&2; return 2; }
        jobs="$2"
        shift 2
        ;;
      --jobs=*|-j*)
        jobs="${1#--jobs=}"
        jobs="${jobs#-j}"
        shift
        ;;
      --)
        shift
        if [ "$#" -gt 0 ]; then extra_args+=("$@"); fi
        break
        ;;
      *)
        extra_args+=("$1")
        shift
        ;;
    esac
  done

  local -a cmd=(cmake --build "$build_dir")
  # Ninja takes jobs from the shared pool unless an explicit job count was asked for.
  if [ -n "${WB_JOBSERVER:-}" ] && [ -z "$jobs" ]; then
    # No "-j" here: a make 3.81 started by a build rule would read it as "no limit".
    cmd=(env "MAKEFLAGS=--jobserver-auth=fifo:$WB_JOBSERVER" "${cmd[@]}")
  fi
  if [ "${#targets[@]}" -gt 0 ]; then
    local t
    for t in "${targets[@]}"; do
      cmd+=(--target "$t")
    done
  fi
  if [ -n "$jobs" ]; then
    cmd+=(--parallel "$jobs")
  fi
  if [ "${#extra_args[@]}" -gt 0 ]; then
    cmd+=(-- "${extra_args[@]}")
  fi

  "${cmd[@]}"
}
