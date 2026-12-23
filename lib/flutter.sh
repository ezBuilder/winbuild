# winbuild Flutter Windows release assembler. Source this; never execute.
#
# Usage:
#   wb_flutter <app-dir> [--arch x64|arm64] [--release] [--out <dir>]
#       [--build-name <x.y.z>] [--build-number <n>]
#       [--target <file>] [--flavor <name>] [--dart-define K=V]... [--dart-define-from-file <path>]...
#       [--obfuscate --split-debug-info <dir>] [--no-tree-shake-icons]
#
# Produces the same folder as `flutter build windows --release` on macOS:
#   1. Dart side (app.so, assets, native assets) via lib/flutter_assemble.sh.
#   2. Runner exe and plugin DLLs via lib/flutter_runner.sh.
#   3. The app's own CMake install rules into a staging folder.
#   4. L0/L1 checks on the staging folder (lib/verify.sh wb_gate).
#   5. Publish to <app-dir>/build/windows/<arch>/runner/Release (or --out <dir>).
# A build that fails any step leaves the previous output untouched.

_wb_fl_lib="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
if ! declare -F wb_flutter_assemble >/dev/null 2>&1; then
  # shellcheck source=./flutter_assemble.sh
  . "$_wb_fl_lib/flutter_assemble.sh"
fi
if ! declare -F wb_flutter_runner >/dev/null 2>&1; then
  # shellcheck source=./flutter_runner.sh
  . "$_wb_fl_lib/flutter_runner.sh"
fi
if ! declare -F wb_gate >/dev/null 2>&1; then
  # shellcheck source=./verify.sh
  . "$_wb_fl_lib/verify.sh"
fi
if ! declare -F wb_publish >/dev/null 2>&1; then
  # shellcheck source=./publish.sh
  . "$_wb_fl_lib/publish.sh"
fi
unset _wb_fl_lib

wb_flutter_release_dir() {
  local app_dir="${1:-}" arch="${2:-x64}"
  [ -n "$app_dir" ] || { echo "usage: wb_flutter_release_dir <app-dir> [arch]" >&2; return 2; }
  wb_flutter_validate_arch "$arch" || return 1
  local abs_dir
  abs_dir="$(cd "$app_dir" && pwd)" || return 1
  printf '%s/build/windows/%s/runner/Release\n' "$abs_dir" "$arch"
}

wb_flutter() {
  if [ "$#" -lt 1 ]; then
    echo "usage: wb_flutter <app-dir> [--arch x64|arm64] [--release] [--out <dir>] [flutter build options]" >&2
    return 2
  fi

  local app_dir="$1"
  shift

  local arch="x64" out_dir=""
  local -a dart_args=() runner_args=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --release) shift ;;
      --debug|--profile)
        echo "winbuild: wb_flutter currently supports --release only (got '$1')" >&2
        return 1
        ;;
      --obfuscate|--no-tree-shake-icons) dart_args+=("$1"); shift ;;
      --arch|--out|--build-name|--build-number|--target|--flavor|--split-debug-info|--dart-define|--dart-define-from-file)
        [ "$#" -ge 2 ] || { echo "winbuild: $1 requires a value" >&2; return 2; }
        case "$1" in
          --arch) arch="$2" ;;
          --out) out_dir="$2" ;;
          --build-name|--build-number) runner_args+=("$1" "$2") ;;
          *) dart_args+=("$1" "$2") ;;
        esac
        shift 2
        ;;
      --*=*) set -- "${1%%=*}" "${1#*=}" "${@:2}" ;;
      *)
        echo "winbuild: unknown option '$1' for wb_flutter" >&2
        return 2
        ;;
    esac
  done

  wb_flutter_validate_arch "$arch" || return 1
  if [ ! -d "$app_dir" ]; then
    echo "winbuild: app directory not found: $app_dir" >&2
    return 1
  fi
  app_dir="$(cd "$app_dir" && pwd)"
  if [ ! -f "$app_dir/pubspec.yaml" ] || [ ! -f "$app_dir/windows/CMakeLists.txt" ]; then
    echo "winbuild: not a Flutter Windows app directory: $app_dir" >&2
    return 1
  fi
  [ -n "$out_dir" ] || out_dir="$app_dir/build/windows/$arch/runner/Release"
  mkdir -p "$out_dir" || return 1
  out_dir="$(cd "$out_dir" && pwd)"

  # Every arch of one app shares build/ and windows/flutter/ephemeral/.
  wb_with_lock "flutter-app-$(wb_path_hash "$app_dir")" _wb_fl_build || return 1
  echo "winbuild: assembled Windows $arch release at $out_dir" >&2
}

# Uses app_dir, arch, out_dir, dart_args, runner_args from wb_flutter.
_wb_fl_build() {
  local key cmake_dir stage
  key="$(wb_path_hash "$app_dir")/windows-$arch-release"
  cmake_dir="$WINBUILD_CACHE/flutter-runner/$key"
  stage="$WINBUILD_CACHE/flutter-stage/$key"

  wb_mark_used "$(dirname "$cmake_dir")" "$app_dir" || return 1
  wb_mark_used "$(dirname "$stage")" "$app_dir" || return 1

  local root overlay
  wb_flutter_prepare "$app_dir" || return 1
  root="$(wb_flutter_root "$app_dir")" && overlay="$(wb_flutter_overlay "$root" "$arch")" || return 1
  WB_FLUTTER_OVERLAY="$arch:$root|$overlay"

  wb_flutter_assemble "$app_dir" "$arch" ${dart_args[@]+"${dart_args[@]}"} || return 1
  wb_flutter_runner "$app_dir" "$cmake_dir" "$arch" --config Release \
    ${runner_args[@]+"${runner_args[@]}"} -- "-DCMAKE_INSTALL_PREFIX=$stage" || return 1

  # The app's install rules know every file a plugin bundles; a hand-written copy list does not.
  rm -rf "$stage" || return 1
  mkdir -p "$stage" || return 1
  cmake --install "$cmake_dir" >/dev/null || return 1
  find "$stage" -name '._*' -delete

  wb_gate "$stage" --arch "$arch" --flutter >&2 || {
    echo "winbuild: output failed verification; $out_dir was not updated (staged at $stage)" >&2
    return 1
  }
  wb_publish "$stage" "$out_dir" "$app_dir" || return 1
  local exe
  wb_record_artifact "$arch" "$out_dir"
  for exe in "$stage"/*.exe; do
    wb_record_artifact "$arch" "$out_dir/$(basename "$exe")"
  done
}
