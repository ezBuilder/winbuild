# winbuild common environment. Source this; never execute.
# Mac-native Windows cross toolchain: clang-cl + lld-link + llvm-lib/rc/mt against an
# xwin-splatted MSVC CRT + Windows SDK sysroot. Wine is used ONLY for single-shot
# Windows-only tools (Flutter gen_snapshot.exe, ISCC.exe); no VM.
#
# Layout (override with WINBUILD_HOME):
#   $WINBUILD_HOME/llvm        -> LLVM release for macOS arm64 (clang-cl, lld-link, llvm-rc, llvm-lib, llvm-mt)
#   $WINBUILD_HOME/winsysroot  -> xwin --splat output (VC/Tools/MSVC/<ver>, Windows Kits/10)
#   $WINBUILD_HOME/wine        -> Wine Devel.app (x86_64, runs under Rosetta)
#   $WINBUILD_HOME/wineprefix  -> dedicated WINEPREFIX (never the user's default prefix)
#   $WINBUILD_HOME/cache       -> per-target build caches (cargo target dirs, cmake build dirs)

: "${WINBUILD_HOME:=$HOME/.winbuild}"
export WINBUILD_HOME
: "${WINBUILD_HOMEBREW:=$HOME/.homebrew}"
export WINBUILD_HOMEBREW
export WINBUILD_ROOT="${WINBUILD_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)}"
export WINBUILD_LLVM="$WINBUILD_HOME/llvm"
export WINBUILD_SYSROOT="$WINBUILD_HOME/winsysroot"
export WINBUILD_WINE_BIN="$WINBUILD_HOME/wine/Wine Devel.app/Contents/Resources/wine/bin"
export WINBUILD_CACHE="$WINBUILD_HOME/cache"
export WINEPREFIX="$WINBUILD_HOME/wineprefix"
export WINEDEBUG="${WINEDEBUG:--all}"

# Prepend LLVM so clang-cl/lld-link resolve, but keep Apple's cc/ld first for host
# (macOS) builds: proc-macro/build-script dylibs must be linked by the system linker.
# The last two are where wb_find_bin looks, so a build finds every tool doctor reports.
for _wb_dir in "$WINBUILD_LLVM/bin" "$WINBUILD_HOMEBREW/bin" "${CARGO_HOME:-$HOME/.cargo}/bin"; do
  case ":$PATH:" in *":$_wb_dir:"*) ;; *) export PATH="$PATH:$_wb_dir" ;; esac
done
unset _wb_dir

# Resolve a host tool: $WINBUILD_HOMEBREW/bin -> $CARGO_HOME/bin -> PATH.
# Shared by doctor/bootstrap/sign/verify so every module reports and runs the same binary.
wb_find_bin() {
  local name="$1"
  local cargo_home="${CARGO_HOME:-$HOME/.cargo}"
  if [ -x "$WINBUILD_HOMEBREW/bin/$name" ]; then
    printf '%s\n' "$WINBUILD_HOMEBREW/bin/$name"
    return 0
  fi
  if [ -x "$cargo_home/bin/$name" ]; then
    printf '%s\n' "$cargo_home/bin/$name"
    return 0
  fi
  command -v "$name" 2>/dev/null
}

# Newest MSVC toolset dir in the sysroot (same choice as toolchain/clang-cl.cmake).
wb_msvc_dir() {
  local d last=""
  for d in "$WINBUILD_SYSROOT/VC/Tools/MSVC"/*/; do
    [ -d "$d" ] && last="${d%/}"
  done
  [ -n "$last" ] || return 1
  printf '%s\n' "$last"
}

# cl.exe version matching the sysroot CRT (14.44.x -> 19.44). clang-cl otherwise reports
# its built-in default (19.33), so _MSC_VER branches disagree with the CRT being linked.
wb_msc_compat() {
  local v
  v="$(basename "$(wb_msvc_dir)")" || return 1
  case "$v" in
    14.[0-9]*) v="${v#14.}"; printf '19.%s\n' "${v%%.*}" ;;
    *) echo "winbuild: no MSVC toolset found under $WINBUILD_SYSROOT" >&2; return 1 ;;
  esac
}

# Identity of the CRT/UCRT import and static libs. Build tools do not track these as
# inputs, so rust.sh/cmake.sh force a relink when it changes.
wb_sysroot_id() {
  local ucrt="xwin"
  [ -f "$WINBUILD_SYSROOT/.wb-ucrt" ] && ucrt="$(cat "$WINBUILD_SYSROOT/.wb-ucrt")"
  printf '%s ucrt=%s\n' "$(basename "$(wb_msvc_dir)")" "$ucrt"
}

# Tell the CLI about a finished output (lib/cli.sh sets WB_RUN_DIR). Usage: <arch or -> <path>
wb_record_artifact() {
  [ -z "${WB_RUN_DIR:-}" ] || printf '%s\t%s\n' "$1" "$2" >> "$WB_RUN_DIR/artifacts.tsv"
}

# Note that <cache-dir> was used now, and for which project, so `winbuild gc` can tell when it is
# no longer needed. Usage: wb_mark_used <cache-dir> [project]
wb_mark_used() {
  mkdir -p "$1" && printf '%s\n' "${2:-}" > "$1/.wb-used"
}

wb_now_ms() { perl -MTime::HiRes=time -e 'printf "%d", time * 1000'; }

wb_path_hash() { printf '%s' "$1" | shasum -a 256 | cut -c1-16; }

# Run a command while holding a named machine-wide lock. The kernel drops the lock when the
# subshell exits, so a killed build never leaves a stale one. Nesting is allowed.
# Long-lived children must not inherit fd 9 (see wb_wine).
wb_with_lock() {
  local name="$1"
  shift
  mkdir -p "$WINBUILD_HOME/run" || return 1
  (
    exec 9>"$WINBUILD_HOME/run/$name.lock" || exit 1
    if ! /usr/bin/lockf -s -t 0 9; then
      echo "winbuild: waiting for another build ($name)..." >&2
      /usr/bin/lockf -s -t "${WINBUILD_LOCK_TIMEOUT:-3600}" 9 || {
        echo "winbuild: timed out waiting for lock $name" >&2
        exit 1
      }
    fi
    "$@"
  )
}

wb_triple() { case "$1" in x64) echo x86_64-pc-windows-msvc ;; x86) echo i686-pc-windows-msvc ;; arm64) echo aarch64-pc-windows-msvc ;; *) return 1 ;; esac; }
wb_clang_target() { case "$1" in x64) echo x86_64-pc-windows-msvc ;; x86) echo i686-pc-windows-msvc ;; arm64) echo aarch64-pc-windows-msvc ;; *) return 1 ;; esac; }

# Cargo uses only the first of CARGO_ENCODED_RUSTFLAGS, RUSTFLAGS, target.*.rustflags, so an
# inherited (even empty) RUSTFLAGS would silently drop our /winsysroot link argument.
# Fold it into the per-target flags instead.
_wb_absorb_rustflags() {
  local inherited=""
  if [ -n "${CARGO_ENCODED_RUSTFLAGS+x}" ]; then
    case "$CARGO_ENCODED_RUSTFLAGS" in
      *" "*) echo "winbuild: CARGO_ENCODED_RUSTFLAGS with spaces inside an argument is not supported" >&2; return 1 ;;
    esac
    inherited="$(printf '%s' "$CARGO_ENCODED_RUSTFLAGS" | tr '\037' ' ')"
  elif [ -n "${RUSTFLAGS+x}" ]; then
    inherited="$RUSTFLAGS"
  fi
  unset CARGO_ENCODED_RUSTFLAGS RUSTFLAGS
  if [ -n "$inherited" ]; then
    export WINBUILD_EXTRA_RUSTFLAGS="$inherited ${WINBUILD_EXTRA_RUSTFLAGS:-}"
  fi
}

# Export cc-rs / cargo variables for one Windows arch. Host (darwin) vars are untouched.
wb_cargo_env() {
  local arch="$1" t u
  t="$(wb_triple "$arch")" || { echo "winbuild: unknown arch $arch" >&2; return 1; }
  u="$(echo "$t" | tr 'a-z-' 'A-Z_')"
  local tl="${t//-/_}"
  local cflags
  cflags="--target=$(wb_clang_target "$arch") /winsysroot $WINBUILD_SYSROOT -fms-compatibility-version=$(wb_msc_compat)" || return 1
  _wb_absorb_rustflags || return 1
  export "CC_${tl}=$WINBUILD_LLVM/bin/clang-cl"
  export "CXX_${tl}=$WINBUILD_LLVM/bin/clang-cl"
  export "AR_${tl}=$WINBUILD_LLVM/bin/llvm-lib"
  export "CFLAGS_${tl}=$cflags"
  export "CXXFLAGS_${tl}=$cflags"
  export "CARGO_TARGET_${u}_LINKER=$WINBUILD_LLVM/bin/lld-link"
  export "CARGO_TARGET_${u}_RUSTFLAGS=-Clink-arg=/winsysroot:$WINBUILD_SYSROOT ${WINBUILD_EXTRA_RUSTFLAGS:-}"
  # Host build scripts / proc-macros are macOS dylibs: stripping them with a non-Apple
  # strip corrupts LINKEDIT (measured: "mis-aligned LINKEDIT string pool", E0463).
  export CARGO_PROFILE_RELEASE_BUILD_OVERRIDE_STRIP=none
  export CARGO_PROFILE_DEV_BUILD_OVERRIDE_STRIP=none
}

# Wine is an x86_64 program: it needs Rosetta, which macOS 27 is the last to have, and a sandbox
# that lets it start. Installing Wine again helps with neither.
wb_x86_runs() { /usr/bin/arch -x86_64 /usr/bin/true 2>/dev/null; }
wb_sandbox_allows_wine() { python3 "$WINBUILD_ROOT/lib/sandbox_probe.py" 2>/dev/null; }

# Print the version of the installed Wine. Fails when it does not start: being there is not enough.
wb_wine_version() {
  local version
  version="$("$WINBUILD_WINE_BIN/wine" --version 2>/dev/null)" && [ -n "$version" ] && printf '%s\n' "$version"
}

# Run a Windows-only tool once under Wine (no VM). Usage: wb_wine <exe> [args...]
# The wineserver is shared by every build using this WINEPREFIX: start it with an idle
# timeout and never kill it (-k), or a finishing build would abort the others mid-write.
# A non-zero status only means a server is already running. fd 9 is the build lock.
wb_wine() {
  "$WINBUILD_WINE_BIN/wineserver" "-p${WINBUILD_WINE_IDLE:-60}" >/dev/null 2>&1 9>&- || true
  "$WINBUILD_WINE_BIN/wine" "$@" 9>&-
}

# Convert a mac path to a Wine path (Z: maps /).
wb_winpath() { printf 'Z:%s' "$(cd "$(dirname "$1")" && pwd)/$(basename "$1")" | tr '/' '\\'; }
