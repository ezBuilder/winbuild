# winbuild Rust cross-compilation module. Source this after lib/env.sh.
# Usage:
#   wb_cargo <crate-dir> [--arch x64|x86|arm64[,...]] [cargo args...]
#
# Several architectures are built by one cargo process, which shares the cores between them.
# Sets Windows MSVC target triple, lld-link linker, cc-rs CC/CXX/AR/CFLAGS via
# wb_cargo_env, ensures the rustup target is installed, and caches artifacts in
# $WINBUILD_CACHE/cargo/<sha256-prefix-of-crate-dir>.

wb_cargo_target_dir() {
  local crate_dir="$1"
  local abs_dir hash
  abs_dir="$(cd "$crate_dir" && pwd)" || return 1
  hash="$(wb_path_hash "$abs_dir")"
  printf '%s/cargo/%s\n' "$WINBUILD_CACHE" "$hash"
}

# Cargo does not track the CRT libs: after a sysroot change, drop linked images so the next
# build relinks them (compiled crates stay cached).
_wb_cargo_sync_sysroot() {
  local target_dir="$1" id stamp
  stamp="$target_dir/.wb-sysroot"
  id="$(wb_sysroot_id)" || return 1
  if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$id" ]; then
    return 0
  fi
  # Only images cargo itself linked (it writes a .d file next to them); DLLs that build
  # scripts put in the same folders would not be recreated.
  local image
  while IFS= read -r -d '' image; do
    [ ! -f "${image%.*}.d" ] || rm -f "$image" || return 1
  done < <(find "$target_dir" -type f \( -path '*-pc-windows-msvc/*/deps/*' -o -path '*-pc-windows-msvc/*/examples/*' \) \
    \( -name '*.exe' -o -name '*.dll' \) -print0)
  printf '%s\n' "$id" > "$stamp"
}

wb_cargo_ensure_target() {
  local triple="$1"
  local installed
  installed="$(rustup target list --installed || true)"
  if ! grep -qx -- "$triple" <<< "$installed"; then
    rustup target add "$triple"
  fi
}

# WINBUILD_SCCACHE=1: reuse compiled dependencies between project folders and worktrees. Off by
# default: it keeps a server process for ten minutes, and cached code can carry the source path
# of the folder that compiled it first. Runs in the build's subshell.
_wb_cargo_sccache() {
  local bin root="$1"
  [ "${WINBUILD_SCCACHE:-0}" = 1 ] || return 0
  bin="$(wb_find_bin sccache)" || {
    echo "winbuild: sccache not found in PATH (install with: brew install sccache, or unset WINBUILD_SCCACHE)" >&2
    return 1
  }
  export RUSTC_WRAPPER="$bin" SCCACHE_DIR="$WINBUILD_CACHE/sccache" SCCACHE_CACHE_SIZE="${SCCACHE_CACHE_SIZE:-5G}"
  # A server of our own: these settings must not affect the user's other sccache builds.
  export SCCACHE_SERVER_PORT="${WINBUILD_SCCACHE_PORT:-14226}"
  # The direct mode can miss changed headers (mozilla/sccache#3155). The base directories let
  # another checkout of the same project hit the cache.
  export SCCACHE_DIRECT=false SCCACHE_BASEDIRS="$root:$CARGO_TARGET_DIR" SCCACHE_BASEDIRS_GIT_ROOT=true
  "$bin" --start-server >/dev/null 2>&1 7>&- 9>&- || true # already running
}

# Did the caller set a job count? Arguments after "--" are for the program, not for cargo.
_wb_cargo_has_jobs() {
  local arg
  [ -z "${CARGO_BUILD_JOBS:-}" ] || return 0
  for arg in "$@"; do
    case "$arg" in
      --) return 1 ;;
      -j*|--jobs|--jobs=*) return 0 ;;
    esac
  done
  return 1
}

wb_cargo() {
  if [ "$#" -lt 1 ]; then
    echo "usage: wb_cargo <crate-dir> [--arch x64|x86|arm64[,...]] [cargo args...]" >&2
    return 2
  fi

  local crate_dir="$1"
  shift

  if [ ! -d "$crate_dir" ]; then
    echo "winbuild: crate directory not found: $crate_dir" >&2
    return 1
  fi

  local arch="x64"
  local -a cargo_args=()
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
      *)
        cargo_args+=("$1")
        shift
        ;;
    esac
  done

  if [ "${#cargo_args[@]}" -eq 0 ]; then
    cargo_args=(build --release)
  fi

  local one triple target_dir
  local -a targets=()
  target_dir="$(wb_cargo_target_dir "$crate_dir")" || return 1
  wb_mark_used "$target_dir" "$(cd "$crate_dir" && pwd)" || return 1
  for one in ${arch//,/ }; do
    triple="$(wb_triple "$one")" || { echo "winbuild: unknown arch $one" >&2; return 1; }
    wb_cargo_ensure_target "$triple" || return 1
    targets+=(--target "$triple")
  done
  [ "${#targets[@]}" -gt 0 ] || { echo "winbuild: --arch requires a value" >&2; return 2; }
  _wb_cargo_sync_sysroot "$target_dir" || return 1

  # Insert the --target options right after the cargo subcommand unless already supplied.
  local has_target=0 arg
  for arg in "${cargo_args[@]}"; do
    case "$arg" in
      --target|--target=*) has_target=1; break ;;
    esac
  done

  local -a final_args=()
  if [ "$has_target" -eq 0 ]; then
    final_args=("${cargo_args[0]}" "${targets[@]}" "${cargo_args[@]:1}")
  else
    final_args=("${cargo_args[@]}")
  fi

  (
    for one in ${arch//,/ }; do
      wb_cargo_env "$one" || exit 1
    done
    # Share the job pool, unless the caller chose a job count: cargo would ignore it. The pool is
    # passed as an open descriptor, because build scripts hand this on to macOS's make 3.81,
    # which fails on the "fifo:" form.
    if [ -n "${WB_JOBSERVER:-}" ] && ! _wb_cargo_has_jobs "${final_args[@]}"; then
      exec 7<>"$WB_JOBSERVER" || exit 1
      export CARGO_MAKEFLAGS="-j --jobserver-fds=7,7 --jobserver-auth=7,7"
    fi
    export CARGO_TARGET_DIR="$target_dir"
    # Another cargo, such as Homebrew's, may come first on PATH, but has no Windows targets.
    local rust_bin
    rust_bin="$(dirname "$(wb_find_bin rustup)")"
    [ ! -x "$rust_bin/cargo" ] || export PATH="$rust_bin:$PATH"
    export PATH="$WINBUILD_ROOT/toolchain/rust-tools:$PATH"
    cd "$crate_dir" || exit 1
    _wb_cargo_sccache "$PWD" || exit 1
    cargo "${final_args[@]}"
  )
}
