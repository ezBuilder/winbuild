# winbuild toolchain bootstrap module. Source this after lib/env.sh.
# Usage:
#   wb_bootstrap [--accept-license]
#
# Idempotently installs or repairs the macOS-native Windows cross toolchain under
# $WINBUILD_HOME without sudo or secrets:
#   - LLVM (clang-cl, lld-link, llvm-lib, llvm-rc, llvm-mt)
#   - xwin + winsysroot (CRT + Windows SDK for x64, x86, arm64)
#   - serviced UCRT in the sysroot (toolchain/ucrt.lock)
#   - Wine Devel + dedicated WINEPREFIX, where Wine can run at all
#   - rustup Windows MSVC targets (x64, x86, arm64)
#   - osslsigncode via Homebrew (~/.homebrew)

if ! declare -F _wb_llvm_missing >/dev/null 2>&1; then
  # shellcheck source=./doctor.sh
  . "${WINBUILD_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)}/lib/doctor.sh"
fi

: "${WINBUILD_LLVM_VERSION:=23.1.5}"
: "${WINBUILD_LLVM_URL:=https://github.com/llvm/llvm-project/releases/download/llvmorg-${WINBUILD_LLVM_VERSION}/LLVM-${WINBUILD_LLVM_VERSION}-macOS-ARM64.tar.xz}"
: "${WINBUILD_LLVM_SHA256:=aba592b4a15e8f90c634c5367b51ec8418b8bcd2829865db331a17dc9418dcff}"
: "${WINBUILD_WINE_VERSION:=11.23}"
: "${WINBUILD_WINE_URL:=https://github.com/Gcenx/macOS_Wine_builds/releases/download/${WINBUILD_WINE_VERSION}/wine-devel-${WINBUILD_WINE_VERSION}-macos-x64.tar.xz}"
: "${WINBUILD_WINE_SHA256:=65b8b5c9a3efce2c9048e3f1210d2e16800266fd641b4ed608a74332fad23a40}"

# Terms of what is downloaded from Microsoft. xwin 0.10 shows the first link and asks before it
# downloads the MSVC runtime and the Windows SDK; the UCRT package on nuget.org names the second.
WINBUILD_MS_TERMS="https://go.microsoft.com/fwlink/?LinkId=2086102 https://aka.ms/WinSDKLicenseURL"

# May bootstrap go on without asking? Only the user can accept the terms: with --accept-license,
# with the variable xwin reads, or earlier (wb_bootstrap records it, so a repair does not ask
# again). Nothing is asked either while nothing of Microsoft's has to be downloaded.
_wb_ms_terms_settled() {
  _wb_ms_terms_in_env && return 0
  [ "$(cat "$WINBUILD_HOME/ms-terms-accepted" 2>/dev/null)" != "$WINBUILD_MS_TERMS" ] || return 0
  _wb_sysroot_info >/dev/null && _wb_ucrt_info >/dev/null
}

_wb_ms_terms_in_env() {
  case "${XWIN_ACCEPT_LICENSE:-}" in 1|true) ;; *) return 1 ;; esac
}

_wb_ms_terms_message() {
  echo "bootstrap still has to download Microsoft's Visual C++ runtime, Windows SDK, or UCRT, and only the user can accept their license terms: ${WINBUILD_MS_TERMS% *} (runtime and SDK) and ${WINBUILD_MS_TERMS#* } (UCRT). Nothing was downloaded; ask the user, and add --accept-license only if they agree"
}

# Unpack a .tar.xz while it downloads, so neither the archive nor unwanted files are written to
# disk. <dest> appears only after the checksum matched.
# Usage: _wb_install_archive <url> <sha256> <dest> [tar options and patterns...]
_wb_install_archive() {
  local attempt status=1
  echo "bootstrap: downloading $1 (this can take a few minutes)"
  # curl cannot retry by itself here: what it already sent to tar cannot be taken back.
  for attempt in 1 2 3; do
    status=0
    (_wb_install_archive_once "$@") || status=$?
    [ "$status" -eq 7 ] || return "$status"
    [ "$attempt" -eq 3 ] || sleep 2
  done
  echo "winbuild: failed to download $1" >&2
  return 1
}

# Runs in a subshell, whose exit removes the partial files. Status 7: the transfer failed.
_wb_install_archive_once() {
  local url="$1" sha="$2" dest="$3" status got
  shift 3
  mkdir -p "$(dirname "$dest")" || return 1
  WB_STAGE="$(mktemp -d "$(dirname "$dest")/.install.XXXXXX")" || return 1
  trap 'rm -rf "${WB_STAGE:?}"' EXIT
  trap 'exit 143' INT TERM HUP
  mkdir "$WB_STAGE/files" || return 1
  curl -fsSL "$url" \
    | python3 "$WINBUILD_ROOT/lib/hash_tee.py" "$WB_STAGE/sha256" \
    | tar -xJf - -C "$WB_STAGE/files" "$@"
  status="${PIPESTATUS[*]}"
  [ "${status%% *}" = 0 ] || return 7
  got="$(cat "$WB_STAGE/sha256" 2>/dev/null || true)"
  if [ "$got" != "$sha" ]; then
    echo "winbuild: checksum mismatch for $url (got $got, expected $sha); set the matching WINBUILD_*_SHA256 when you change the version" >&2
    return 1
  fi
  if [ "$status" != "0 0 0" ]; then
    echo "winbuild: failed to unpack $url" >&2
    return 1
  fi
  rm -rf "${dest:?}" && mv "$WB_STAGE/files" "$dest"
}

_wb_bootstrap_llvm() {
  if _wb_llvm_missing >/dev/null 2>&1; then
    echo "bootstrap: llvm ok (skip)"
    return 0
  fi

  local target_dir="$WINBUILD_HOME/toolchain/llvm-${WINBUILD_LLVM_VERSION}" file
  local -a patterns=()
  for file in "${WINBUILD_LLVM_FILES[@]}"; do patterns+=("*/$file"); done
  _wb_install_archive "$WINBUILD_LLVM_URL" "$WINBUILD_LLVM_SHA256" "$target_dir" \
    --strip-components=1 "${patterns[@]}" || return 1

  if [ -d "$WINBUILD_LLVM" ] && [ ! -L "$WINBUILD_LLVM" ]; then
    rm -rf "${WINBUILD_LLVM:?}"
  fi
  ln -sfn "$target_dir" "$WINBUILD_LLVM"
  _wb_llvm_missing >/dev/null 2>&1 || { echo "winbuild: llvm incomplete after extract" >&2; return 1; }
  echo "bootstrap: llvm installed ($WINBUILD_LLVM)"
}

_wb_bootstrap_xwin() {
  if wb_find_bin xwin >/dev/null 2>&1; then
    echo "bootstrap: xwin ok (skip)"
    return 0
  fi

  local cargo_bin
  cargo_bin="$(wb_find_bin cargo || true)"
  [ -n "$cargo_bin" ] || { echo "winbuild: cargo not found in PATH (needed to install xwin)" >&2; return 1; }

  echo "bootstrap: installing xwin via cargo"
  "$cargo_bin" install --locked xwin || return 1
  wb_find_bin xwin >/dev/null 2>&1 || { echo "winbuild: xwin not found after install" >&2; return 1; }
}

_wb_bootstrap_sysroot() {
  if _wb_sysroot_info >/dev/null 2>&1; then
    echo "bootstrap: winsysroot ok (skip)"
    return 0
  fi

  local xwin_bin
  xwin_bin="$(wb_find_bin xwin || true)"
  [ -n "$xwin_bin" ] || { echo "winbuild: xwin not found" >&2; return 1; }

  mkdir -p "$WINBUILD_HOME/xwin-cache" "$WINBUILD_SYSROOT"
  echo "bootstrap: splatting winsysroot (x64, x86, arm64)"
  # wb_bootstrap has made sure of the consent. xwin 0.10 takes only "true" or "false" from the
  # variable and would refuse a 1.
  env -u XWIN_ACCEPT_LICENSE "$xwin_bin" --accept-license \
    --cache-dir "$WINBUILD_HOME/xwin-cache" \
    --arch x86_64 --arch x86 --arch aarch64 \
    splat --use-winsysroot-style --preserve-ms-arch-notation \
    --output "$WINBUILD_SYSROOT" || return 1

  _wb_sysroot_info >/dev/null 2>&1 || { echo "winbuild: winsysroot incomplete after splat" >&2; return 1; }
  rm -rf "${WINBUILD_HOME:?}/xwin-cache"
  echo "bootstrap: winsysroot ready ($WINBUILD_SYSROOT)"
}

# xwin 0.10 installs the UCRT from an older standalone package instead of the SDK's own.
# Statically linked output then carries outdated CRT code (reported: broken printf on arm64).
# The replaced files are kept in $WINBUILD_HOME/backup/ucrt-xwin.
_wb_bootstrap_ucrt() {
  wb_with_lock bootstrap-ucrt _wb_install_ucrt
}

# Move <new> to <dst>, keeping what was at <dst> as <backup> (an older backup is replaced).
_wb_replace_dir() {
  local new="$1" dst="$2" backup="$3"
  if [ -d "$dst" ]; then
    rm -rf "$backup" || return 1
    mv "$dst" "$backup" || return 1
  fi
  mv "$new" "$dst"
}

_wb_install_ucrt() {
  if _wb_ucrt_info >/dev/null; then
    echo "bootstrap: ucrt ok (skip)"
    return 0
  fi

  local inc lib stage backup="$WINBUILD_HOME/backup/ucrt-xwin" part
  inc="$(_wb_first_subdir "$WINBUILD_SYSROOT/Windows Kits/10/Include")" || return 1
  lib="$(_wb_first_subdir "$WINBUILD_SYSROOT/Windows Kits/10/Lib")" || return 1
  stage="$(mktemp -d "$WINBUILD_HOME/.ucrt.XXXXXX")" || return 1
  echo "bootstrap: installing ucrt $(_wb_ucrt_pinned)"
  if ! python3 "$WINBUILD_ROOT/lib/fetch_zip_members.py" "$WINBUILD_ROOT/toolchain/ucrt.lock" "$stage"; then
    rm -rf "$stage"
    echo "winbuild: failed to download the UCRT" >&2
    return 1
  fi

  # Each part can be repeated: an interrupted run may have moved some directories already.
  rm -f "$WINBUILD_SYSROOT/.wb-ucrt"
  mkdir -p "$backup" || return 1
  _wb_replace_dir "$stage/include" "$inc/ucrt" "$backup/include" || return 1
  for part in "${WINBUILD_WINDOWS_ARCHES[@]}"; do
    _wb_replace_dir "$stage/lib/$part" "$lib/ucrt/$part" "$backup/$part" || return 1
  done
  rm -rf "$stage"
  _wb_ucrt_pinned > "$WINBUILD_SYSROOT/.wb-ucrt" || return 1
  echo "bootstrap: ucrt ready"
}

# Only Inno Setup, and Flutter without gen-snapshot, need Wine. Where it cannot run, everything
# else is still worth installing.
_wb_bootstrap_wine() {
  local reason=""
  if ! wb_x86_runs; then
    reason="x86_64 programs do not run on this Mac (no Rosetta)"
  elif ! wb_sandbox_allows_wine; then
    reason="this sandbox does not allow it to start; run bootstrap again outside the sandbox to add it"
  else
    _wb_install_wine || return 1
    wb_wine_version >/dev/null || reason="it was just installed but does not start"
  fi
  if [ -n "$reason" ]; then
    echo "winbuild: warning: Wine was skipped: $reason. Inno Setup builds will not work here, nor Flutter builds until 'winbuild gen-snapshot' has run" >&2
    return 0
  fi
  _wb_init_wineprefix
}

# A Wine that does not start is installed again; nothing else would repair it.
_wb_install_wine() {
  if wb_wine_version >/dev/null; then
    echo "bootstrap: wine ok (skip)"
  else
    # Gecko and Mono (290 MB) are for browser controls and .NET programs; no build runs those.
    _wb_install_archive "$WINBUILD_WINE_URL" "$WINBUILD_WINE_SHA256" "$WINBUILD_HOME/wine" \
      --exclude '*/share/wine/gecko' --exclude '*/share/wine/mono' || return 1
    xattr -dr com.apple.quarantine "$WINBUILD_HOME/wine/Wine Devel.app" 2>/dev/null || true
    _wb_wine_ready || { echo "winbuild: wine missing after extract" >&2; return 1; }
    echo "bootstrap: wine installed ($WINBUILD_WINE_BIN/wine)"
  fi
}

_wb_init_wineprefix() {
  if _wb_wineprefix_ready; then
    echo "bootstrap: wineprefix ok (skip)"
  else
    mkdir -p "$WINEPREFIX"
    echo "bootstrap: initializing dedicated wineprefix ($WINEPREFIX)"
    # The overrides keep Wine from asking to download Gecko and Mono.
    WINEDEBUG=-all WINEDLLOVERRIDES="mscoree=;mshtml=" "$WINBUILD_WINE_BIN/wineboot" --init || return 1
    # The registry files checked below are written when the server exits.
    "$WINBUILD_WINE_BIN/wineserver" -w || return 1
    _wb_wineprefix_ready || { echo "winbuild: wineprefix not initialized" >&2; return 1; }
  fi
}

_wb_bootstrap_rustup_targets() {
  local rustup_bin missing
  rustup_bin="$(wb_find_bin rustup || true)"
  [ -n "$rustup_bin" ] || { echo "winbuild: rustup not found in PATH" >&2; return 1; }

  if missing="$(_wb_rustup_missing_targets "$rustup_bin")"; then
    echo "bootstrap: rustup-targets ok (skip)"
    return 0
  fi

  echo "bootstrap: installing rustup targets: $missing"
  # shellcheck disable=SC2086
  "$rustup_bin" target add $missing || return 1
}

_wb_bootstrap_osslsigncode() {
  if wb_find_bin osslsigncode >/dev/null 2>&1; then
    echo "bootstrap: osslsigncode ok (skip)"
    return 0
  fi

  local brew_bin=""
  if [ -x "$WINBUILD_HOMEBREW/bin/brew" ]; then
    brew_bin="$WINBUILD_HOMEBREW/bin/brew"
  else
    brew_bin="$(command -v brew 2>/dev/null || true)"
  fi
  [ -n "$brew_bin" ] || { echo "winbuild: brew not found under $WINBUILD_HOMEBREW or in PATH (needed to install osslsigncode; see https://brew.sh)" >&2; return 1; }

  echo "bootstrap: installing osslsigncode via $brew_bin"
  HOMEBREW_NO_AUTO_UPDATE=1 "$brew_bin" install osslsigncode || return 1
  wb_find_bin osslsigncode >/dev/null 2>&1 || { echo "winbuild: osslsigncode missing after brew install" >&2; return 1; }
}

wb_bootstrap() {
  mkdir -p "$WINBUILD_HOME" "$WINBUILD_CACHE" || return 1
  if [ "${1:-}" = --accept-license ] || _wb_ms_terms_in_env; then
    printf '%s\n' "$WINBUILD_MS_TERMS" > "$WINBUILD_HOME/ms-terms-accepted" || return 1
  elif ! _wb_ms_terms_settled; then
    echo "winbuild: $(_wb_ms_terms_message)" >&2
    return 1
  fi
  # rustup first: it has to be there already, and without it the large downloads would be in vain.
  local part
  for part in rustup_targets llvm xwin sysroot ucrt wine osslsigncode; do
    # The tools that do the work do not always say what failed in a form winbuild recognises.
    "_wb_bootstrap_$part" || { echo "winbuild: bootstrap stopped at: $part" >&2; return 1; }
  done
  echo "bootstrap: done"
}
