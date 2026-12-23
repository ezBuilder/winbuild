# winbuild Flutter Dart-side build. Source this; never execute.
# Runs the official `flutter assemble` Windows release target on macOS (see
# lib/flutter_sdk.sh), which generates the Dart plugin registrant, compiles the kernel,
# runs build hooks (native assets), AOT-compiles app.so, and copies assets.
#
#   wb_flutter_prepare <app-dir>      resolve packages with the SDK used for the build; run it first
#   wb_flutter_assemble <app-dir> <arch> [--target <file>] [--flavor <name>]
#       [--dart-define K=V]... [--dart-define-from-file <path>]...
#       [--obfuscate] [--split-debug-info <dir>] [--no-tree-shake-icons]
#
# Outputs (same places as `flutter build windows`):
#   <app-dir>/build/windows/app.so
#   <app-dir>/build/flutter_assets/
#   <app-dir>/build/native_assets/windows/

if ! declare -F wb_flutter_overlay >/dev/null 2>&1; then
  # shellcheck source=./flutter_sdk.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)/flutter_sdk.sh"
fi

# Like `flutter build`, always resolve packages first: it points package_config.json at this
# SDK, refreshes generated_plugins.cmake and generated_plugin_registrant.cc (which decide the
# C++ plugins that get built), and lets bin/flutter rebuild an outdated tool snapshot.
wb_flutter_prepare() {
  local root
  root="$(wb_flutter_root "$1")" || return 1
  echo "winbuild: resolving Flutter packages..." >&2
  (cd "$1" && "$root/bin/flutter" pub get 9>&-) >&2
}

# Print one base64 value per Dart define, in the order `flutter build` passes them: files,
# then command line, then the framework version defines read by FlutterVersion.
# Usage: _wb_flutter_dart_defines <flutter-root> [file:<path>|define:<K=V>]...
_wb_flutter_dart_defines() {
  python3 - "$@" <<'PY'
import base64, json, pathlib, re, sys

def fail(msg):
    sys.exit(f"winbuild: {msg}")

def env_file(path, text):
    out = {}
    for line in map(str.strip, text.splitlines()):
        if not line or line.startswith("#"):
            continue
        m = re.match(r"^\s*([a-zA-Z_][a-zA-Z0-9_]*)\s*=\s*(.*)?$", line)
        if not m or (m.group(2) or "").startswith('"""'):
            fail(f"{path}: unsupported line for key {line.split('=')[0].strip()!r}")
        key, value = m.group(1), m.group(2) or ""
        for pattern in (r'^"(.*)"\s*(#.*)?$', r"^'(.*)'\s*(#.*)?$", r"^`(.*)`\s*(#.*)?$", r"^([^#\s]*)\s*(#.*)?$"):
            q = re.match(pattern, value)
            if q:
                value = q.group(1)
                break
        out[key] = value
    return out

def dart_str(path, key, v):
    if isinstance(v, bool):
        return "true" if v else "false"
    if v is None:
        return "null"
    if isinstance(v, (str, int, float)):
        return str(v)
    fail(f"{path}: value of {key!r} must be a string, number, or boolean")

root, from_files, defines = pathlib.Path(sys.argv[1]), {}, []
for arg in sys.argv[2:]:
    kind, value = arg.split(":", 1)
    if kind == "file":
        p = pathlib.Path(value)
        if not p.is_file():
            fail(f"--dart-define-from-file: not found: {p}")
        text = p.read_text(encoding="utf-8-sig")
        try:
            data = json.loads(text) if text.strip().startswith("{") else env_file(p, text)
        except json.JSONDecodeError as e:
            fail(f"{p}: invalid JSON ({e})")
        from_files.update({k: dart_str(p, k, v) for k, v in data.items()})
    else:
        if "=" not in value:
            fail(f"--dart-define expects KEY=VALUE, got {value.split('=')[0]!r}")
        defines.append(value)

version = json.loads((root / "bin/cache/flutter.version.json").read_text(encoding="utf-8"))
reserved = {
    "FLUTTER_VERSION": version["frameworkVersion"],
    "FLUTTER_CHANNEL": version["channel"],
    "FLUTTER_GIT_URL": version["repositoryUrl"],
    "FLUTTER_FRAMEWORK_REVISION": version["frameworkRevision"][:10],
    "FLUTTER_ENGINE_REVISION": version["engineRevision"][:10],
    "FLUTTER_DART_VERSION": version["dartSdkVersion"],
}
user = [f"{k}={v}" for k, v in from_files.items()] + defines
for d in user:
    key = d.split("=", 1)[0]
    if key in reserved or key in ("FLUTTER_APP_FLAVOR", "FLUTTER_ENABLED_FEATURE_FLAGS"):
        fail(f"{key} is set by the Flutter framework and cannot be defined")
for d in user + [f"{k}={v}" for k, v in reserved.items()]:
    print(base64.b64encode(d.encode("utf-8")).decode("ascii"))
PY
}

# `flutter: default-flavor:` from pubspec.yaml, used when --flavor is not given.
_wb_flutter_default_flavor() {
  awk '
    /^[^ \t#]/ { in_flutter = ($0 ~ /^flutter:/) }
    in_flutter && /^[ \t]+default-flavor:/ {
      sub(/^[ \t]+default-flavor:[ \t]*/, ""); sub(/[ \t]*(#.*)?$/, ""); gsub(/["'"'"']/, ""); print; exit
    }' "$1"
}

wb_flutter_assemble() {
  local app_dir="${1:-}" arch="${2:-}"
  if [ -z "$app_dir" ] || [ -z "$arch" ]; then
    echo "usage: wb_flutter_assemble <app-dir> <arch> [options]" >&2
    return 2
  fi
  shift 2
  wb_flutter_validate_arch "$arch" || return 1
  [ -d "$app_dir" ] || { echo "winbuild: app directory not found: $app_dir" >&2; return 1; }
  app_dir="$(cd "$app_dir" && pwd)"

  local target="${WINBUILD_FLUTTER_TARGET:-lib/main.dart}" flavor="" obfuscate=false split="" shake=true
  local -a define_args=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --target|--flavor|--split-debug-info|--dart-define|--dart-define-from-file)
        [ "$#" -ge 2 ] || { echo "winbuild: $1 requires a value" >&2; return 2; }
        case "$1" in
          --target) target="$2" ;;
          --flavor) flavor="$2" ;;
          --split-debug-info) split="$2" ;;
          --dart-define) define_args+=("define:$2") ;;
          --dart-define-from-file)
            case "$2" in /*) define_args+=("file:$2") ;; *) define_args+=("file:$app_dir/$2") ;; esac ;;
        esac
        shift 2
        ;;
      --target=*|--flavor=*|--split-debug-info=*|--dart-define=*|--dart-define-from-file=*)
        set -- "${1%%=*}" "${1#*=}" "${@:2}"
        ;;
      --obfuscate) obfuscate=true; shift ;;
      --no-tree-shake-icons) shake=false; shift ;;
      *) echo "winbuild: unknown option '$1' for wb_flutter_assemble" >&2; return 2 ;;
    esac
  done
  if [ "$obfuscate" = true ] && [ -z "$split" ]; then
    echo "winbuild: --obfuscate requires --split-debug-info <dir> (otherwise crash stacks cannot be decoded)" >&2
    return 2
  fi
  if [ ! -f "$app_dir/$target" ]; then
    echo "winbuild: Flutter entry point not found: $app_dir/$target" >&2
    return 1
  fi

  local root overlay defines line
  root="$(wb_flutter_root "$app_dir")" || return 1
  overlay="$(wb_flutter_overlay "$root" "$arch")" || return 1
  defines="$(_wb_flutter_dart_defines "$root" ${define_args[@]+"${define_args[@]}"})" || return 1

  [ -n "$flavor" ] || flavor="$(_wb_flutter_default_flavor "$app_dir/pubspec.yaml")"
  local -a args=(
    assemble
    --output=build
    "-dTargetPlatform=windows-$arch"
    -dBuildMode=release
    "-dTargetFile=$target"
    "-dTreeShakeIcons=$shake"
    -dTrackWidgetCreation=false
    "-dDartObfuscation=$obfuscate"
  )
  [ -z "$flavor" ] || args+=("-dFlavor=$flavor")
  if [ -n "$split" ]; then
    case "$split" in /*) ;; *) split="$app_dir/$split" ;; esac
    mkdir -p "$split" || return 1
    args+=("-dSplitDebugInfo=$split")
  fi
  while IFS= read -r line; do
    [ -z "$line" ] || args+=("--dart-define=$line")
  done <<< "$defines"
  args+=("release_bundle_windows-${arch}_assets")

  echo "winbuild: flutter assemble (windows-$arch release)..." >&2
  if ! (cd "$app_dir" && wb_flutter_tool "$overlay" "${args[@]}") >&2; then
    echo "winbuild: flutter assemble failed for $app_dir" >&2
    return 1
  fi

  local out
  for out in windows/app.so flutter_assets/AssetManifest.bin; do
    [ -s "$app_dir/build/$out" ] || { echo "winbuild: flutter assemble did not produce build/$out" >&2; return 1; }
  done
}
