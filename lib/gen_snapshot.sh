# winbuild gen_snapshot: the Dart AOT compiler for Windows apps, built to run on macOS.
# Loaded by lib/flutter_sdk.sh; never execute.
#
#   wb_gen_snapshot [<app-dir>] [--arch x64,arm64]   build and install it for a Flutter SDK
#   wb_gen_snapshot_path <flutter-root> <arch>       path of the installed one; fails if none
#
# Google publishes it only as a Windows program. On a Mac that takes Wine and Rosetta, which
# agent sandboxes block and macOS 28 drops. The Dart sources can target Windows from any host;
# toolchain/gen_snapshot/dart.patch selects that and removes what made the output depend on the
# host. Nothing is installed unless it fits the engine and writes the same bytes as Google's:
# compared directly where Wine runs, else with toolchain/gen_snapshot/official.txt. An install
# that could not be compared at all has no "compared" file next to it and is reported.

# GN reads the build files of any Dart version, so one pinned build is enough.
WINBUILD_GN_REV="6e8dcdebbadf4f8aa75e6a4b6e0bdf89dce1513a"
WINBUILD_GN_SHA256="55221a54947f22e819a1a49574d50876bd91d35534468d432cf2fa83f88c7897"

# The Dart version of a Flutter SDK. Fails while its cache is still that of an earlier checkout.
_wb_gs_dart_rev() {
  local rev
  _wb_flutter_cache_current "$1" || return 1
  rev="$(tr -d '[:space:]' 2>/dev/null < "$1/bin/cache/dart-sdk/revision")" || return 1
  [ "${#rev}" -eq 40 ] && printf '%s\n' "$rev"
}

# One folder per Dart version and per everything of ours that shapes the compiler, so neither a
# Flutter upgrade nor a changed patch can leave a stale one in use.
_wb_gs_dir() {
  local rev ours src="$WINBUILD_ROOT/toolchain/gen_snapshot"
  rev="$(_wb_gs_dart_rev "$1")" || return 1
  ours="$(cat "$src/dart.patch" "$src/ucrt_qsort.cc" "$src/args.gn" | shasum -a 256 | cut -c1-8)"
  printf '%s\n' "$WINBUILD_HOME/gen_snapshot/${rev:0:12}-$ours/$2"
}

# What a check was made with: another engine or check.dart calls for a new one.
_wb_gs_check_id() {
  { wb_flutter_engine_version "$1" && cat "$WINBUILD_ROOT/toolchain/gen_snapshot/check.dart"; } | shasum -a 256 | cut -d' ' -f1
}

# Has the installed compiler passed the current check? Usage: <flutter-root> <arch>
_wb_gs_compared() {
  local id=""
  { read -r id _ < "$(_wb_gs_dir "$1" "$2")/compared"; } 2>/dev/null
  [ "$id" = "$(_wb_gs_check_id "$1")" ]
}

# WINBUILD_GEN_SNAPSHOT=wine keeps using gen_snapshot.exe.
wb_gen_snapshot_path() {
  local dir
  [ "${WINBUILD_GEN_SNAPSHOT:-}" != wine ] || return 1
  dir="$(_wb_gs_dir "$1" "$2")" && [ -x "$dir/gen_snapshot" ] && printf '%s\n' "$dir/gen_snapshot"
}

wb_gen_snapshot() {
  local app="" arches="x64 arm64" arch root rev
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --arch)
        [ -n "${2:-}" ] || { echo "winbuild: --arch requires a value" >&2; return 2; }
        arches="$(printf '%s' "$2" | tr ',' ' ')"
        shift 2
        ;;
      --arch=*) set -- --arch "${1#*=}" "${@:2}" ;;
      -*) echo "winbuild: unknown option '$1' for gen-snapshot" >&2; return 2 ;;
      *)
        [ -z "$app" ] || { echo "usage: winbuild gen-snapshot [app-dir] [--arch x64,arm64]" >&2; return 2; }
        app="$1"
        shift
        ;;
    esac
  done
  [ -z "$app" ] || [ -d "$app" ] || { echo "winbuild: app directory not found: $app" >&2; return 1; }
  root="$(wb_flutter_root "$app")" || return 1
  [ -n "${arches// /}" ] || { echo "winbuild: --arch requires a value" >&2; return 2; }
  for arch in $arches; do
    wb_flutter_validate_arch "$arch" || return 2
  done
  wb_flutter_refresh "$root" >&2 || return 1
  rev="$(_wb_gs_dart_rev "$root")" || { echo "winbuild: no Dart revision in $root/bin/cache/dart-sdk" >&2; return 1; }

  wb_with_lock gen-snapshot _wb_gs_install "$root" "$rev" "$arches" || return 1
  for arch in $arches; do
    echo "winbuild: gen_snapshot for Windows $arch: $(_wb_gs_dir "$root" "$arch")/gen_snapshot"
    wb_record_artifact "$arch" "$(_wb_gs_dir "$root" "$arch")/gen_snapshot"
  done
}

# Runs under the lock, so a second caller finds what the first one installed.
_wb_gs_install() {
  local root="$1" rev="$2" arches="$3" arch
  local -a todo=()
  # First those that were installed where nothing could be compared, or by an earlier check.dart.
  for arch in $arches; do
    [ ! -x "$(_wb_gs_dir "$root" "$arch")/gen_snapshot" ] || _wb_gs_compared "$root" "$arch" || todo+=("$arch")
  done
  [ "${#todo[@]}" -eq 0 ] || _wb_gs_recheck "$root" "${todo[@]}" || return 1
  todo=()
  for arch in $arches; do
    [ -x "$(_wb_gs_dir "$root" "$arch")/gen_snapshot" ] || todo+=("$arch")
  done
  [ "${#todo[@]}" -eq 0 ] || _wb_gs_build "$root" "$rev" "${todo[@]}"
}

_wb_gs_build() (
  root="$1" rev="$2" out=""
  shift 2
  for tool in git ninja; do
    wb_find_bin "$tool" >/dev/null || { echo "winbuild: $tool not found in PATH" >&2; exit 1; }
  done
  # Dart's build scripts look for the macOS SDK inside Xcode itself.
  if ! [ -d "$(xcode-select -p 2>/dev/null)/Platforms/MacOSX.platform" ]; then
    echo "winbuild: Xcode not found at $(xcode-select -p 2>/dev/null) (the Command Line Tools alone are not enough; after installing it: sudo xcode-select -s /Applications/Xcode.app)" >&2
    exit 1
  fi

  mkdir -p "$WINBUILD_HOME" && stage="$(mktemp -d "$WINBUILD_HOME/.install.XXXXXX")" || exit 1
  trap 'rm -rf "${stage:?}"' EXIT
  trap 'exit 143' INT TERM HUP
  sdk="$stage/sdk"
  _wb_gs_check_kernel "$root" "$stage/check.dill" || exit 1
  _wb_gs_fetch "$sdk" "$rev" || exit 1
  # Indented, or the result would show the lines of git as errors in the caller's project.
  if ! git -C "$sdk" apply "$WINBUILD_ROOT/toolchain/gen_snapshot/dart.patch" 2> "$stage/apply.log"; then
    sed 's/^/  /' "$stage/apply.log" >&2
    echo "winbuild: toolchain/gen_snapshot/dart.patch does not fit Dart $rev; Flutter builds keep using Wine" >&2
    exit 1
  fi
  cp "$WINBUILD_ROOT/toolchain/gen_snapshot/ucrt_qsort.cc" "$sdk/runtime/bin/" || exit 1
  _wb_gs_toolchain "$sdk/buildtools/mac-arm64/clang" || exit 1

  for arch in "$@"; do
    # Most objects do not depend on the target, so the second build starts from the first.
    [ -z "$out" ] || cp -Rcp "$sdk/$out" "$sdk/out/$arch" || exit 1
    out="out/$arch"
    _wb_gs_compile "$sdk" "$out" "$arch" "$rev" || exit 1
    rm -f "$sdk/$out/exe.stripped/compared"
    _wb_gs_check "$sdk/$out/exe.stripped/gen_snapshot" "$root" "$arch" "$stage/check.dill" || exit 1
    dest="$(_wb_gs_dir "$root" "$arch")" || exit 1
    mkdir -p "$dest" && cp "$sdk/$out/exe.stripped/gen_snapshot" "$dest/.new.$$" || exit 1
    [ ! -f "$sdk/$out/exe.stripped/compared" ] || cp "$sdk/$out/exe.stripped/compared" "$dest/compared" || exit 1
    mv -f "$dest/.new.$$" "$dest/gen_snapshot" || exit 1
  done
)

# Removes each installed compiler that turns out to be wrong.
_wb_gs_recheck() (
  root="$1" failed=0
  shift
  stage="$(mktemp -d "$WINBUILD_HOME/.install.XXXXXX")" || exit 1
  trap 'rm -rf "${stage:?}"' EXIT
  trap 'exit 143' INT TERM HUP
  _wb_gs_check_kernel "$root" "$stage/check.dill" || exit 1
  for arch in "$@"; do
    dir="$(_wb_gs_dir "$root" "$arch")" || exit 1
    _wb_gs_check "$dir/gen_snapshot" "$root" "$arch" "$stage/check.dill" && continue
    [ $? -ne 3 ] || rm -f "$dir/gen_snapshot"
    failed=1
  done
  exit "$failed"
)

# Check out <rev> of <url> at <dir>, only the paths that match the patterns. Git verifies the
# files against the commit hash.
_wb_gs_checkout() {
  local dir="$1" url="$2" rev="$3"
  shift 3
  if ! git init -q "$dir" || ! git -C "$dir" remote add origin "$url" \
    || ! git -C "$dir" sparse-checkout set --no-cone "$@" \
    || ! git -C "$dir" fetch -q --depth 1 --filter=blob:none origin "$rev" \
    || ! git -C "$dir" -c advice.detachedHead=false checkout -q FETCH_HEAD; then
    echo "winbuild: failed to download $url at $rev" >&2
    return 1
  fi
}

# The Dart sources and the four libraries gen_snapshot is linked with, at the versions Dart pins.
_wb_gs_fetch() {
  local sdk="$1" rev="$2" chromium="https://chromium.googlesource.com" job rc=0
  local -a jobs=()
  export GIT_TERMINAL_PROMPT=0
  echo "winbuild: downloading the Dart sources ($rev)..." >&2
  _wb_gs_checkout "$sdk" https://github.com/dart-lang/sdk.git "$rev" \
    '/*' '!/pkg/' '!/tests/' '!/samples/' '!/docs/' '!/benchmarks/' '!/third_party/' \
    /third_party/double-conversion/ /third_party/boringssl/ /third_party/perfetto/ \
    /third_party/fallback_root_certificates/ || return 1

  local zlib boringssl icu perfetto
  { read -r zlib; read -r boringssl; read -r icu; read -r perfetto; } < <(python3 - "$sdk/DEPS" <<'PY'
import re, sys
deps = open(sys.argv[1], encoding="utf-8").read()
for name in ("zlib", "boringssl", "icu", "perfetto"):
    print(re.search(rf'"{name}_rev": "([0-9a-f]{{40}})"', deps).group(1))
PY
  )
  [ -n "${perfetto:-}" ] || { echo "winbuild: cannot read the library versions in Dart's DEPS file" >&2; return 1; }
  _wb_gs_checkout "$sdk/third_party/zlib" "$chromium/chromium/src/third_party/zlib.git" "$zlib" '/*' &
  jobs+=($!)
  _wb_gs_checkout "$sdk/third_party/boringssl/src" https://boringssl.googlesource.com/boringssl.git "$boringssl" \
    /include/ /crypto/ /ssl/ /pki/ /gen/ /third_party/fiat/ &
  jobs+=($!)
  _wb_gs_checkout "$sdk/third_party/icu" "$chromium/chromium/deps/icu.git" "$icu" \
    '/*.gn' '/*.gni' /source/common/ /source/i18n/ /source/stubdata/ /common/ /flutter/ &
  jobs+=($!)
  _wb_gs_checkout "$sdk/third_party/perfetto/src" "$chromium/external/github.com/google/perfetto" "$perfetto" \
    '/*' '!/docs/' '!/test/' '!/ui/' '!/python/' '!/infra/' &
  jobs+=($!)
  _wb_gs_fetch_gn "$sdk/buildtools/gn" &
  jobs+=($!)
  for job in "${jobs[@]}"; do wait "$job" || rc=1; done
  # Written by Dart's own checkout tool, which would download the whole SDK.
  printf 'build_devtools_from_sources = false\n' > "$sdk/build/config/gclient_args.gni" || rc=1
  return "$rc"
}

_wb_gs_fetch_gn() {
  local url="https://chrome-infra-packages.appspot.com/dl/gn/gn/mac-arm64/+/git_revision:$WINBUILD_GN_REV"
  mkdir -p "$1" || return 1
  if ! curl -fsSL --connect-timeout 15 -o "$1/gn.zip" "$url" || ! unzip -q "$1/gn.zip" gn -d "$1"; then
    echo "winbuild: failed to download $url" >&2
    return 1
  fi
  if [ "$(shasum -a 256 "$1/gn" | cut -d' ' -f1)" != "$WINBUILD_GN_SHA256" ]; then
    echo "winbuild: failed to download $url: wrong checksum" >&2
    return 1
  fi
}

# Dart's build files expect Google's own clang there. Apple's does as well, matches the installed
# macOS SDK, and saves a 1.6 GB download.
_wb_gs_toolchain() {
  local dir="$1" tool
  mkdir -p "$dir/bin" "$dir/.versions" || return 1
  # Dart links with lld and a static libc++, which Xcode does not have. Dropping those options
  # here instead of in dart.patch keeps the patch small, so it fits more Dart versions.
  cat > "$dir/bin/clang++" <<SH || return 1
#!/bin/bash
args=()
for a in "\$@"; do
  case "\$a" in -Wl,--icf=*|-nostdlib++|*/libc++.a) ;; *) args+=("\$a") ;; esac
done
exec "$(xcrun -f clang++)" "\${args[@]}"
SH
  chmod +x "$dir/bin/clang++"
  for tool in clang dsymutil; do
    ln -sfn "$(xcrun -f "$tool")" "$dir/bin/$tool" || return 1
  done
  ln -sfn "$(xcrun -f strip)" "$dir/bin/llvm-strip" || return 1
  for tool in llvm-ar llvm-nm; do
    ln -sfn "$WINBUILD_LLVM/bin/$tool" "$dir/bin/$tool" || return 1
  done
  ln -sfn "$(dirname "$(dirname "$(xcrun -f clang)")")/lib" "$dir/lib" || return 1
  printf '{"instance_id":"xcode"}\n' > "$dir/.versions/clang.cipd_version"
}

_wb_gs_compile() {
  local sdk="$1" out="$2" arch="$3" rev="$4"
  local -a cmd=("$(wb_find_bin ninja)" -C "$sdk/$out")
  mkdir -p "$sdk/$out" && cp "$WINBUILD_ROOT/toolchain/gen_snapshot/args.gn" "$sdk/$out/args.gn" || return 1
  printf 'dart_target_arch = "%s"\ndart_sdk_verification_hash = "%s"\n' "$arch" "${rev:0:10}" >> "$sdk/$out/args.gn" || return 1
  echo "winbuild: building gen_snapshot for Windows $arch..." >&2
  (cd "$sdk" && buildtools/gn/gn gen "$out" --root-target=//runtime/bin:gen_snapshot) >&2 || return 1
  [ -z "${WB_JOBSERVER:-}" ] || cmd=(env "MAKEFLAGS=--jobserver-auth=fifo:$WB_JOBSERVER" "${cmd[@]}")
  "${cmd[@]}" gen_snapshot >&2
}

# Compile check.dart the way Flutter compiles an app. The made-up URI keeps the path of this
# checkout out of the output.
_wb_gs_check_kernel() {
  local cache="$1/bin/cache"
  # Not part of what Flutter downloads on its first run, only on its first build.
  [ -f "$cache/artifacts/engine/common/flutter_patched_sdk_product/platform_strong.dill" ] \
    || "$1/bin/flutter" precache --universal --no-android --no-ios --no-web --no-macos --no-linux --no-windows >&2 || return 1
  "$cache/dart-sdk/bin/dartaotruntime" "$cache/dart-sdk/bin/snapshots/frontend_server_aot.dart.snapshot" \
    --sdk-root "$cache/artifacts/engine/common/flutter_patched_sdk_product/" --target=flutter --aot --tfa \
    --filesystem-scheme org-winbuild --filesystem-root "$WINBUILD_ROOT/toolchain/gen_snapshot" \
    --output-dill "$2" org-winbuild:///check.dart >&2 && [ -s "$2" ] && return 0
  echo "winbuild: cannot compile toolchain/gen_snapshot/check.dart with $1" >&2
  return 1
}

# Usage: _wb_gs_check <gen_snapshot> <flutter-root> <arch> <check.dill>
# Writes "compared" next to the binary when its output is known to be what Google's writes.
# Status 3: the binary is wrong; 1: the check itself failed.
_wb_gs_check() {
  local bin="$1" arch="$3" dill="$4" engine version hash tmp ours official
  local -a args=(--deterministic --snapshot_kind=app-aot-elf --strip)
  engine="$(wb_flutter_engine_ensure "$2" "$arch")" && version="$(wb_flutter_engine_version "$2")" || return 1
  tmp="$(dirname "$dill")/check-$arch"
  "$bin" "${args[@]}" "--elf=$tmp-native.so" "$dill" >&2 || return 1
  # The engine refuses an app whose snapshot hash is not the one it was built with. The hash
  # stands in the output, right before the list of features.
  hash="$(LC_ALL=C grep -aoE '[0-9a-f]{32}product ' "$tmp-native.so" | sed -n 1p)"
  if [ -z "$hash" ] || ! LC_ALL=C grep -qaF "${hash%product }" "$engine/flutter_windows.dll"; then
    echo "winbuild: the gen_snapshot built for $arch does not fit $engine/flutter_windows.dll" >&2
    return 3
  fi
  ours="$(shasum -a 256 "$tmp-native.so" | cut -d' ' -f1)"
  if wb_sandbox_allows_wine && wb_wine_version >/dev/null; then
    wb_wine "$engine/gen_snapshot.exe" "${args[@]}" "--elf=$(wb_winpath "$tmp-official.so")" "$(wb_winpath "$dill")" >&2 || return 1
    official="$(shasum -a 256 "$tmp-official.so" | cut -d' ' -f1)"
    echo "winbuild: official.txt entry: $version $arch $official" >&2
  else
    official="$(awk -v v="$version" -v a="$arch" '$1 == v && $2 == a { print $3 }' "$WINBUILD_ROOT/toolchain/gen_snapshot/official.txt")"
  fi
  if [ -z "$official" ]; then
    echo "winbuild: warning: gen_snapshot for $arch was not compared with gen_snapshot.exe: Wine does not run here, and official.txt does not list this Flutter version" >&2
    return 0
  fi
  if [ "$ours" != "$official" ]; then
    echo "winbuild: the gen_snapshot built for $arch does not write the same output as gen_snapshot.exe; Flutter builds keep using Wine" >&2
    return 3
  fi
  echo "winbuild: gen_snapshot for $arch writes the same bytes as gen_snapshot.exe" >&2
  printf '%s %s\n' "$(_wb_gs_check_id "$2")" "$official" > "$(dirname "$bin")/compared"
}
