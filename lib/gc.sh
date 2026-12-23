# winbuild disk cleanup. Source this after lib/env.sh.
#
#   wb_gc [--dry-run] [--days <n>]
#
# Removes only what winbuild can download or build again: installer downloads, toolchain parts
# no build uses, and caches of projects that are gone or were not built for <n> days (30).
# Build outputs in $WINBUILD_HOME/out are never touched.

if ! declare -F _wb_llvm_missing >/dev/null 2>&1; then
  # shellcheck source=./doctor.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)/doctor.sh"
fi

wb_gc() {
  local dry=0 days=30 freed=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --dry-run) dry=1; shift ;;
      --days)
        case "${2:-}" in
          ''|*[!0-9]*) echo "winbuild: --days requires a value (number of days)" >&2; return 2 ;;
        esac
        days="$2"
        shift 2
        ;;
      --days=*) set -- --days "${1#*=}" "${@:2}" ;;
      *) echo "winbuild: unknown option '$1' for gc" >&2; return 2 ;;
    esac
  done
  # A running build may be reading the toolchain that is about to be replaced.
  if [ "$dry" -eq 0 ] && _wb_gc_build_running; then
    echo "winbuild: another build is running; run gc when it has finished" >&2
    return 1
  fi
  wb_with_lock gc _wb_gc_run
}

# Run folders are named date-time-pid and get an "rc" file at the end (lib/cli.sh).
_wb_gc_build_running() {
  local run
  for run in "$WINBUILD_HOME"/logs/[0-9]*-[0-9]*-[0-9]*; do
    [ -d "$run" ] && [ ! -f "$run/rc" ] && [ "$run" != "${WB_RUN_DIR:-}" ] || continue
    kill -0 "${run##*-}" 2>/dev/null && return 0
  done
  return 1
}

_wb_gc_run() {
  local dir marker project wine_share="$WINBUILD_WINE_BIN/../share/wine"

  _wb_gc_llvm || return 1
  _wb_gc_remove "$WINBUILD_HOME/dl" "installer downloads" || return 1
  if _wb_sysroot_info >/dev/null; then
    _wb_gc_remove "$WINBUILD_HOME/xwin-cache" "Windows SDK downloads, already unpacked" || return 1
  fi
  if _wb_ucrt_info >/dev/null; then
    _wb_gc_remove "$WINBUILD_HOME/backup/ucrt-xwin" "the outdated UCRT that was replaced" || return 1
  fi
  for dir in gecko mono; do
    _wb_gc_remove "$wine_share/$dir" "Wine's browser and .NET, which no build uses" || return 1
  done
  # Left behind by an install that was killed. A day is longer than any install takes.
  while IFS= read -r dir; do
    _wb_gc_remove "$dir" "interrupted install" || return 1
  done < <(find "$WINBUILD_HOME" "$WINBUILD_HOME/toolchain" -maxdepth 1 -type d -mtime +0 \
    \( -name '.install.*' -o -name '.ucrt.*' -o -name '.slim.*' \) 2>/dev/null)
  # Written by earlier versions of winbuild only.
  for dir in flutter-aot flutter-bundle flutter-published; do
    _wb_gc_remove "$WINBUILD_CACHE/$dir" "cache of an earlier winbuild version" || return 1
  done

  for dir in "$WINBUILD_CACHE"/{cargo,cmake,flutter-runner,flutter-stage,flutter-engine,flutter-sdk,build-stage}/*; do
    [ -d "$dir" ] || continue
    marker="$dir/.wb-used"
    if [ -f "$marker" ]; then
      project="$(cat "$marker")"
      if [ -n "$project" ] && [ ! -e "$project" ] && _wb_gc_reachable "$project"; then
        _wb_gc_remove "$dir" "cache of $project, which no longer exists" || return 1
        continue
      fi
    else
      marker="$dir"
    fi
    if [ -n "$(find "$marker" -maxdepth 0 -mtime "+$days")" ]; then
      _wb_gc_remove "$dir" "cache not used for $days days" || return 1
    fi
  done

  if [ "$dry" -eq 1 ]; then
    echo "gc: would free $((freed / 1024)) MB"
  else
    echo "gc: freed $((freed / 1024)) MB"
  fi
}

# False for a path on an external disk that is not connected now.
_wb_gc_reachable() {
  local volume
  case "$1" in
    /Volumes/*) volume="${1#/Volumes/}"; [ -d "/Volumes/${volume%%/*}" ] ;;
  esac
}

# Usage: _wb_gc_remove <path> <reason>. Refuses anything that is not below the winbuild home, or
# below its cache or Wine folder where those are links to another disk.
_wb_gc_remove() {
  local path="$1" reason="$2" kb root allowed=0
  [ -e "$path" ] || return 0
  path="$(cd "$(dirname "$path")" && pwd -P)/$(basename "$path")" || return 1
  for root in "$WINBUILD_HOME" "$WINBUILD_CACHE" "$WINBUILD_HOME/wine"; do
    root="$(cd "$root" 2>/dev/null && pwd -P)" || continue
    case "$path" in
      "${root%/}"/?*) [ "$root" = / ] || allowed=1 ;;
    esac
  done
  if [ "$allowed" -eq 0 ]; then
    echo "winbuild: warning: gc skipped $path, which is outside $WINBUILD_HOME" >&2
    return 0
  fi
  kb="$(du -sk "$path" | cut -f1)"
  freed=$((freed + kb))
  echo "gc: $((kb / 1024)) MB  $path  ($reason)"
  [ -z "${WB_RUN_DIR:-}" ] || printf '%s\t%s\t%s\n' "$((kb * 1024))" "$path" "$reason" >> "$WB_RUN_DIR/removed.tsv"
  [ "$dry" -eq 1 ] || rm -rf "${path:?}"
}

# The official LLVM archive unpacks to 7.6 GB, of which builds use WINBUILD_LLVM_FILES. Clone
# those into a folder of their own, switch over, and drop everything else in toolchain/.
_wb_gc_llvm() {
  local current slim dir
  [ -L "$WINBUILD_LLVM" ] && _wb_llvm_missing >/dev/null || return 0
  current="$(readlink -f "$WINBUILD_LLVM")"
  if [ -e "$current/bin/mlir-opt" ]; then
    slim="$WINBUILD_HOME/toolchain/llvm-$(_wb_llvm_version)"
    if [ "$dry" -eq 0 ]; then
      _wb_llvm_clone_slim "$current" "$slim" || return 1
      ln -sfn "$slim" "$WINBUILD_LLVM" || return 1
      _wb_llvm_missing >/dev/null || { ln -sfn "$current" "$WINBUILD_LLVM"; echo "winbuild: gc kept the full LLVM; the slim copy is incomplete" >&2; return 1; }
    fi
  else
    slim="$current"
  fi
  for dir in "$WINBUILD_HOME/toolchain"/*; do
    [ -d "$dir" ] && [ "$(readlink -f "$dir")" != "$(readlink -f "$slim" 2>/dev/null || echo "$slim")" ] || continue
    _wb_gc_remove "$dir" "LLVM tools that no build uses" || return 1
  done
}

_wb_llvm_clone_slim() (
  from="$1" to="$2"
  stage="$(mktemp -d "$WINBUILD_HOME/toolchain/.slim.XXXXXX")" || exit 1
  trap 'rm -rf "${stage:?}"' EXIT
  trap 'exit 143' INT TERM HUP
  for pattern in "${WINBUILD_LLVM_FILES[@]}"; do
    # The patterns are written for tar; the only wildcard is the clang major version.
    for file in "$from"/$pattern; do
      [ -e "$file" ] || continue
      file="${file#"$from"/}"
      mkdir -p "$stage/files/$(dirname "$file")" || exit 1
      cp -RcP "$from/$file" "$stage/files/$file" || exit 1
    done
  done
  "$stage/files/bin/clang-cl" --version >/dev/null || exit 1
  rm -rf "${to:?}" && mv "$stage/files" "$to"
)
