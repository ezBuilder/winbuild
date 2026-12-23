# winbuild Flutter SDK access: SDK discovery, Windows engine artifacts, and an overlay SDK
# in which the official `flutter assemble` Windows targets work on macOS.
# Source this; never execute.
#
#   wb_flutter_root <app-dir>                  Flutter SDK used by the app
#   wb_flutter_engine_version <flutter-root>
#   wb_flutter_engine_ensure <root> <arch>     cached windows-<arch>-release engine dir
#   wb_flutter_overlay <root> <arch>           overlay SDK root (never modifies <root>)
#   wb_flutter_tool <overlay> <args...>        run flutter_tools against the overlay

if ! declare -F wb_with_lock >/dev/null 2>&1; then
  # shellcheck source=./env.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)/env.sh"
fi

# shellcheck source=./gen_snapshot.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)/gen_snapshot.sh"

WB_FLUTTER_OVERLAY="" # "<arch>:<root>|<overlay>" once lib/flutter.sh has prepared it

wb_flutter_validate_arch() {
  case "${1:-}" in
    x64|arm64) return 0 ;;
    *)
      echo "winbuild: unsupported Flutter Windows arch '${1:-}' (expected x64 or arm64)" >&2
      return 1
      ;;
  esac
}

# WINBUILD_FLUTTER_ROOT > FLUTTER_ROOT > the SDK that resolved the app's packages >
# `flutter` on PATH > ~/development/flutter. Kernel, engine, and runner must all use this one.
wb_flutter_root() {
  local app_dir="${1:-}" root="" bin
  if [ -n "${WINBUILD_FLUTTER_ROOT:-}" ]; then
    root="$WINBUILD_FLUTTER_ROOT"
  elif [ -n "${FLUTTER_ROOT:-}" ]; then
    root="$FLUTTER_ROOT"
  elif [ -n "$app_dir" ] && [ -f "$app_dir/.dart_tool/package_config.json" ]; then
    root="$(python3 - "$app_dir/.dart_tool/package_config.json" <<'PY'
import json, pathlib, sys, urllib.parse
cfg = pathlib.Path(sys.argv[1])
for pkg in json.loads(cfg.read_text(encoding="utf-8")).get("packages", []):
    if pkg.get("name") == "flutter":
        uri = pkg.get("rootUri", "")
        path = urllib.parse.unquote(urllib.parse.urlparse(uri).path)
        base = pathlib.Path(path) if uri.startswith("file://") else (cfg.parent / path).resolve()
        root = base.parent.parent  # <sdk>/packages/flutter
        if (root / "bin/internal/engine.version").is_file():
            print(root)
        break
PY
)" || root=""
  fi
  if [ -z "$root" ] && bin="$(command -v flutter 2>/dev/null)"; then
    root="$(cd "$(dirname "$(readlink -f "$bin")")/.." && pwd)"
    [ -f "$root/bin/internal/engine.version" ] || root=""
  fi
  [ -n "$root" ] || root="$HOME/development/flutter"
  if [ ! -f "$root/bin/internal/engine.version" ]; then
    echo "winbuild: no Flutter SDK at $root (set WINBUILD_FLUTTER_ROOT)" >&2
    return 1
  fi
  (cd "$root" && pwd)
}

wb_flutter_engine_version() {
  local ver
  ver="$(tr -d '[:space:]' < "$1/bin/internal/engine.version")" || return 1
  if [ -z "$ver" ]; then
    echo "winbuild: empty Flutter engine.version in $1" >&2
    return 1
  fi
  printf '%s\n' "$ver"
}

# After a checkout of another version, <root>/bin/cache still holds the old Dart and tool until
# Flutter runs once.
_wb_flutter_cache_current() {
  local ver
  ver="$(wb_flutter_engine_version "$1" 2>/dev/null)" || return 1
  [ -f "$1/bin/cache/flutter_tools.snapshot" ] \
    && grep -q "\"engineRevision\": \"$ver\"" "$1/bin/cache/flutter.version.json" 2>/dev/null
}

wb_flutter_refresh() {
  _wb_flutter_cache_current "$1" || "$1/bin/flutter" --version 9>&-
}

# Download <url> and install the unpacked zip at <dest>. <probe> must exist inside it.
# Runs under wb_with_lock, so <dest> cannot appear between the check and the move.
_wb_flutter_install_zip() {
  local url="$1" dest="$2" probe="$3" stage
  [ -f "$dest/$probe" ] && return 0
  mkdir -p "$(dirname "$dest")" || return 1
  stage="$(mktemp -d "$(dirname "$dest")/.tmp.XXXXXX")" || return 1
  echo "winbuild: downloading $url" >&2
  if ! curl -fsSL --retry 2 --connect-timeout 15 -o "$stage/a.zip" "$url" \
    || ! unzip -q "$stage/a.zip" -d "$stage/unpacked"; then
    echo "winbuild: failed to download or extract $url" >&2
    rm -rf "$stage"
    return 1
  fi
  if [ ! -f "$stage/unpacked/$probe" ]; then
    echo "winbuild: $probe missing in $url" >&2
    rm -rf "$stage"
    return 1
  fi
  rm -rf "$dest"
  if ! mv "$stage/unpacked" "$dest"; then
    rm -rf "$stage"
    return 1
  fi
  rm -rf "$stage"
}

wb_flutter_engine_ensure() {
  local root="$1" arch="$2" ver base cache
  wb_flutter_validate_arch "$arch" || return 1
  ver="$(wb_flutter_engine_version "$root")" || return 1
  cache="$WINBUILD_CACHE/flutter-engine/$ver"
  base="${FLUTTER_STORAGE_BASE_URL:-https://storage.googleapis.com}"
  base="${base%/}/flutter_infra_release/flutter/$ver"
  if [ ! -f "$cache/windows-$arch-release/gen_snapshot.exe" ]; then
    wb_with_lock "flutter-engine-$ver-$arch" _wb_flutter_install_zip \
      "$base/windows-$arch-release/windows-$arch-flutter.zip" \
      "$cache/windows-$arch-release" gen_snapshot.exe || return 1
  fi
  if [ ! -f "$cache/windows-$arch-cpp-client-wrapper/cpp_client_wrapper/core_implementations.cc" ]; then
    wb_with_lock "flutter-engine-$ver-$arch" _wb_flutter_install_zip \
      "$base/windows-$arch/flutter-cpp-client-wrapper.zip" \
      "$cache/windows-$arch-cpp-client-wrapper" cpp_client_wrapper/core_implementations.cc || return 1
  fi
  printf '%s\n' "$cache/windows-$arch-release"
}

# Write stdin to <dst> only when the content differs (assemble and Ninja key on content/mtime).
_wb_write_if_changed() {
  local dst="$1" tmp
  mkdir -p "$(dirname "$dst")" || return 1
  tmp="$(mktemp "$(dirname "$dst")/.wb.XXXXXX")" || return 1
  cat > "$tmp" || { rm -f "$tmp"; return 1; }
  if [ -f "$dst" ] && cmp -s "$tmp" "$dst"; then
    rm -f "$tmp"
  else
    mv -f "$tmp" "$dst"
  fi
}

_wb_copy_if_changed() {
  if [ -f "$2" ] && cmp -s "$1" "$2"; then
    return 0
  fi
  mkdir -p "$(dirname "$2")" || return 1
  # A clone keeps the source mtime. Engine files are dated by their build, so after an SDK
  # change Ninja would take them for older than its outputs and skip the rebuild.
  cp -cf "$1" "$2" && touch "$2"
}

# Copy a tree, touching only files whose content differs. Extra args: relative paths to skip.
_wb_sync_tree() {
  local src="$1" dst="$2" file rel skip
  shift 2
  while IFS= read -r -d '' file; do
    rel="${file#"$src"/}"
    for skip in "$@"; do
      [ "$rel" = "$skip" ] && continue 2
    done
    _wb_copy_if_changed "$file" "$dst/$rel" || return 1
  done < <(find "$src" -type f -print0)
}

# Symlink every entry of <src> into the real directory <dst>, except the given names.
_wb_link_entries() {
  local src="$1" dst="$2" entry name skip
  shift 2
  mkdir -p "$dst" || return 1
  for entry in "$src"/* "$src"/.[!.]*; do
    [ -e "$entry" ] || continue
    name="$(basename "$entry")"
    for skip in "$@"; do
      [ "$name" = "$skip" ] && continue 2
    done
    [ "$(readlink "$dst/$name" 2>/dev/null)" = "$entry" ] || ln -sfn "$entry" "$dst/$name" || return 1
  done
}

# macOS Flutter has no Windows desktop artifacts and no Windows-targeting gen_snapshot, but
# flutter_tools looks them up by path. The overlay is a symlink view of the user's SDK with
# just those directories added, so `flutter assemble` runs its own Windows build graph.
wb_flutter_overlay() {
  local root="$1" arch="$2" ver overlay
  # One build asks twice, for the Dart side and for the runner.
  if [ "${WB_FLUTTER_OVERLAY%%|*}" = "$arch:$root" ]; then
    printf '%s\n' "${WB_FLUTTER_OVERLAY#*|}"
    return 0
  fi
  ver="$(wb_flutter_engine_version "$root")" || return 1
  wb_flutter_engine_ensure "$root" "$arch" >/dev/null || return 1
  overlay="$WINBUILD_CACHE/flutter-sdk/$ver-$(wb_path_hash "$root")"
  wb_mark_used "$WINBUILD_CACHE/flutter-engine/$ver" && wb_mark_used "$overlay" "$root" || return 1
  wb_with_lock "flutter-sdk-$(basename "$overlay")" \
    _wb_flutter_overlay_build "$root" "$arch" "$ver" "$overlay" >&2 || return 1
  printf '%s\n' "$overlay"
}

_wb_flutter_overlay_build() {
  local root="$1" arch="$2" ver="$3" overlay="$4"
  local src="$WINBUILD_CACHE/flutter-engine/$ver"
  local engine="$overlay/bin/cache/artifacts/engine"
  local rel="$engine/windows-$arch-release" common="$engine/windows-$arch" f icu

  # The tool snapshot must match the checked-out framework before its cache is linked.
  wb_flutter_refresh "$root" || return 1

  _wb_link_entries "$root" "$overlay" bin || return 1
  _wb_link_entries "$root/bin" "$overlay/bin" cache || return 1
  _wb_link_entries "$root/bin/cache" "$overlay/bin/cache" artifacts lockfile || return 1
  _wb_link_entries "$root/bin/cache/artifacts" "$overlay/bin/cache/artifacts" engine || return 1
  _wb_link_entries "$root/bin/cache/artifacts/engine" "$engine" \
    windows-x64 windows-x64-release windows-arm64 windows-arm64-release || return 1

  # flutter_tools refuses symlinked desktop artifacts; APFS clones cost no space.
  for f in "$src/windows-$arch-release"/*; do
    case "$f" in *.pdb) continue ;; esac
    [ -f "$f" ] || continue
    _wb_copy_if_changed "$f" "$rel/$(basename "$f")" || return 1
  done
  # assemble copies the 250 MB engine PDB into every app, and nothing in the build reads it.
  printf 'Engine symbols: %s\n' "$src/windows-$arch-release/flutter_windows.dll.pdb" \
    | _wb_write_if_changed "$rel/flutter_windows.dll.pdb" || return 1

  local wrapper="$src/windows-$arch-cpp-client-wrapper/cpp_client_wrapper"
  local encodable="include/flutter/encodable_value.h"
  _wb_sync_tree "$wrapper" "$common/cpp_client_wrapper" "$encodable" || return 1
  local patched
  patched="$(_wb_flutter_patch_encodable_value < "$wrapper/$encodable")" || return 1
  printf '%s\n' "$patched" | _wb_write_if_changed "$common/cpp_client_wrapper/$encodable" || return 1

  for icu in "$src/windows-$arch-release" "$root/bin/cache/artifacts/engine/darwin-x64"; do
    if [ -f "$icu/icudtl.dat" ]; then
      _wb_copy_if_changed "$icu/icudtl.dat" "$common/icudtl.dat" || return 1
      break
    fi
  done
  [ -f "$common/icudtl.dat" ] || { echo "winbuild: icudtl.dat not found in $root" >&2; return 1; }

  wb_gen_snapshot_path "$root" "$arch" >/dev/null \
    || echo "winbuild: compiling Dart for $arch under Wine; 'winbuild gen-snapshot <app-dir>' builds a compiler that needs none" >&2
  _wb_flutter_gen_snapshot_shim "$root" "$arch" | _wb_write_if_changed "$rel/gen_snapshot" || return 1
  chmod +x "$rel/gen_snapshot"
}

# flutter_tools runs <engine>/gen_snapshot; forward it to the macOS build of it if there is one
# (winbuild gen-snapshot), else to gen_snapshot.exe with Wine paths. Both write the same bytes.
_wb_flutter_gen_snapshot_shim() {
  local native
  if native="$(wb_gen_snapshot_path "$1" "$2")"; then
    printf '#!/bin/bash\n# Generated by winbuild (lib/flutter_sdk.sh).\nexec %q "$@"\n' "$native"
    return 0
  fi
  cat <<SHIM
#!/bin/bash
# Generated by winbuild (lib/flutter_sdk.sh).
WINBUILD_ROOT="$WINBUILD_ROOT"
WINBUILD_HOME="$WINBUILD_HOME"
. "\$WINBUILD_ROOT/lib/env.sh"
args=()
for a in "\$@"; do
  case "\$a" in
    /*) a="Z:\$a" ;;
    --*=/*) a="\${a%%=*}=Z:\${a#*=}" ;;
  esac
  args+=("\$a")
done
wb_wine "\$(dirname "\$0")/gen_snapshot.exe" "\${args[@]}"
SHIM
}

# MSVC accepts std::string where plugins pass one to EncodableValue (via the inherited
# std::variant constructor); clang does not. Add the equivalent overloads.
_wb_flutter_patch_encodable_value() {
  python3 -c '
import sys
src = sys.stdin.read()
marker = "explicit EncodableValue(const char* string)"
if marker not in src:
    sys.exit("winbuild: encodable_value.h changed upstream; update lib/flutter_sdk.sh")
compat = """#if defined(__clang__) && defined(_MSC_VER)
  EncodableValue(const std::string& value) : super(value) {}
  EncodableValue(std::string&& value) noexcept : super(std::move(value)) {}
#endif
  """
sys.stdout.write(src if "EncodableValue(const std::string& value)" in src else src.replace(marker, compat + marker, 1))
'
}

# bin/flutter resolves symlinks back to the real SDK, so start the tool snapshot directly.
# flutter_tools looks for Visual Studio under PROGRAMFILES(X86) before running build hooks
# and aborts when it is unset. With no vswhere there, hooks that download prebuilt DLLs run
# normally and hooks that compile C fail with "No compiler configured".
wb_flutter_tool() {
  local overlay="$1"
  shift
  env FLUTTER_ROOT="$overlay" "PROGRAMFILES(X86)=$WINBUILD_HOME/no-visual-studio" \
    "$overlay/bin/cache/dart-sdk/bin/dart" \
    --packages="$overlay/packages/flutter_tools/.dart_tool/package_config.json" \
    "$overlay/bin/cache/flutter_tools.snapshot" --no-version-check "$@" 9>&-
}
