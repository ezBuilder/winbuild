# winbuild Inno Setup 6 module. Source this after lib/env.sh.
# Usage:
#   wb_inno <script.iss> [/DName=Value ...] [/O<out-dir> ...]
#
# Installs Inno Setup 6 once into the dedicated $WINEPREFIX (cached), converts
# macOS paths to Wine Z:\ paths. With /O<out-dir>, the installer appears there only after
# ISCC succeeds: an interrupted compile leaves a truncated exe that still looks like a PE.

: "${WINBUILD_INNO_VERSION:=6.7.3}"
# SHA-256 of that version's package. The same file matched the SHA-512 in the NuGet catalog on
# 2026-12-23.
WINBUILD_INNO_PINNED="6.7.3 f780898e402ff80612cc8d9fcb8c6e02932bd1cb4c900ffdaa31f9341cfb49f4"

wb_inno_iscc_path() {
  local p
  for p in \
    "$WINEPREFIX/drive_c/Program Files (x86)/Inno Setup 6/ISCC.exe" \
    "$WINEPREFIX/drive_c/Program Files/Inno Setup 6/ISCC.exe"; do
    if [ -f "$p" ]; then
      printf '%s\n' "$p"
      return 0
    fi
  done
  return 1
}

wb_inno_ensure() {
  wb_inno_iscc_path >/dev/null 2>&1 || wb_with_lock inno-install _wb_inno_install
}

_wb_inno_install() {
  if wb_inno_iscc_path >/dev/null 2>&1; then
    return 0
  fi

  local ver="$WINBUILD_INNO_VERSION"
  local url="${WINBUILD_INNO_URL:-https://api.nuget.org/v3-flatcontainer/tools.innosetup/${ver}/tools.innosetup.${ver}.nupkg}"
  local dl_dir="$WINBUILD_HOME/dl"
  local pkg="$dl_dir/tools.innosetup.${ver}.nupkg"
  local install_dir="$WINEPREFIX/drive_c/Program Files (x86)/Inno Setup 6" sha="" got

  mkdir -p "$dl_dir" "$WINEPREFIX"

  if [ "$ver" = "${WINBUILD_INNO_PINNED% *}" ] && [ -z "${WINBUILD_INNO_URL:-}" ]; then
    sha="${WINBUILD_INNO_PINNED#* }"
    # Left by an earlier run, possibly from another address.
    [ ! -f "$pkg" ] || [ "$(_wb_inno_sha256 "$pkg")" = "$sha" ] || rm -f "$pkg" || return 1
  else
    echo "winbuild: warning: Inno Setup $ver from $url is used without a checksum; winbuild knows only the one of its default version ${WINBUILD_INNO_PINNED% *}" >&2
  fi

  if [ ! -s "$pkg" ]; then
    echo "winbuild: downloading Inno Setup ${ver}..." >&2
    local tmp="${pkg}.part.$$"
    # macOS's curl can report success after its retries failed, so look at the file as well.
    if ! curl -fSL --retry 2 -o "$tmp" "$url" || [ ! -s "$tmp" ]; then
      rm -f "$tmp"
      echo "winbuild: failed to download Inno Setup from $url" >&2
      return 1
    fi
    got="$(_wb_inno_sha256 "$tmp")"
    if [ -n "$sha" ] && [ "$got" != "$sha" ]; then
      rm -f "$tmp"
      echo "winbuild: failed to download $url: wrong checksum (got $got, expected $sha)" >&2
      return 1
    fi
    mv -f "$tmp" "$pkg" || return 1
  fi

  echo "winbuild: installing Inno Setup ${ver} into $install_dir..." >&2
  local stage
  stage="$(mktemp -d "${TMPDIR:-/tmp}/wb-inno-install.XXXXXX")"
  if ! unzip -q "$pkg" 'tools/*' -d "$stage" || [ ! -f "$stage/tools/ISCC.exe" ]; then
    # A damaged download would fail every later run as well.
    rm -rf "$stage" "$pkg"
    echo "winbuild: failed to extract ISCC.exe from $pkg; run the command again to download it again" >&2
    return 1
  fi
  rm -rf "$install_dir"
  mkdir -p "$(dirname "$install_dir")"
  mv "$stage/tools" "$install_dir"
  rm -rf "$stage"
  rm -f "$pkg"

  if ! wb_inno_iscc_path >/dev/null 2>&1; then
    echo "winbuild: Inno Setup install finished but ISCC.exe was not found in $WINEPREFIX" >&2
    return 1
  fi
}

_wb_inno_sha256() { shasum -a 256 "$1" | cut -d' ' -f1; }

_wb_inno_convert_arg() {
  local arg="$1"
  case "$arg" in
    /D*=/*)
      local key="${arg%%=*}"
      local val="${arg#*=}"
      if [ -e "$val" ] || [ -d "$(dirname "$val")" ]; then
        printf '%s=%s\n' "$key" "$(wb_winpath "$val")"
        return 0
      fi
      ;;
    /O/*)
      local out_dir="${arg#/O}"
      mkdir -p "$out_dir"
      printf '/O%s\n' "$(wb_winpath "$out_dir")"
      return 0
      ;;
  esac
  printf '%s\n' "$arg"
}

wb_inno() {
  if [ "$#" -lt 1 ]; then
    echo "usage: wb_inno <script.iss> [/DName=Value ...] [/O<out-dir> ...]" >&2
    return 2
  fi

  local script="$1"
  shift

  if [ ! -f "$script" ]; then
    echo "winbuild: iss script not found: $script" >&2
    return 1
  fi

  if [ ! -x "$WINBUILD_WINE_BIN/wine" ] || [ ! -x "$WINBUILD_WINE_BIN/wineserver" ]; then
    echo "winbuild: Wine not found under $WINBUILD_WINE_BIN" >&2
    return 1
  fi

  local win_script
  win_script="$(wb_winpath "$script")"

  local -a iscc_args=()
  local arg converted out_dir="" tmp_out=""
  for arg in "$@"; do
    case "$arg" in
      /O/*)
        out_dir="${arg#/O}"
        mkdir -p "$out_dir" || return 1
        tmp_out="$(mktemp -d "$out_dir/.wb-inno.XXXXXX")" || return 1
        arg="/O$tmp_out"
        ;;
    esac
    converted="$(_wb_inno_convert_arg "$arg")"
    iscc_args+=("$converted")
  done

  (
    export LANG="${LANG:-en_US.UTF-8}"
    export LC_ALL="${LC_ALL:-en_US.UTF-8}"
    export MVK_CONFIG_LOG_LEVEL="${MVK_CONFIG_LOG_LEVEL:-0}"

    trap '[ -z "$tmp_out" ] || rm -rf "$tmp_out"' EXIT

    wb_inno_ensure || exit 1

    local iscc win_iscc
    iscc="$(wb_inno_iscc_path)" || exit 1
    win_iscc="$(wb_winpath "$iscc")"

    if [ "${#iscc_args[@]}" -gt 0 ]; then
      wb_wine "$win_iscc" "${iscc_args[@]}" "$win_script" </dev/null || exit $?
    else
      wb_wine "$win_iscc" "$win_script" </dev/null || exit $?
    fi

    if [ -n "$tmp_out" ]; then
      local built
      for built in "$tmp_out"/*; do
        [ -e "$built" ] || { echo "winbuild: ISCC succeeded but wrote no output" >&2; exit 1; }
        mv -f "$built" "$out_dir/" || exit 1
        echo "winbuild: wrote $out_dir/$(basename "$built")" >&2
        wb_record_artifact - "$out_dir/$(basename "$built")"
      done
    fi
  )
}
