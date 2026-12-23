# winbuild `build`: one entry point for every supported stack. Source this after lib/env.sh.
#
#   wb_build_stack <stack> <root> <project-file> <out-dir or ""> <"x64 arm64"> [tool args...]
#
# Every stack is staged, checked with wb_gate, and only then copied to the output folder.

_wb_build_lib="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
for _wb_mod in rust cmake flutter dotnet inno nsis verify publish; do
  # shellcheck disable=SC1090
  . "$_wb_build_lib/$_wb_mod.sh"
done
unset _wb_build_lib _wb_mod

# Run one step and record its result for the CLI. Usage: wb_step <id> <command...>
wb_step() {
  local id="$1" start rc=0 status=ok
  shift
  start="$(wb_now_ms)"
  "$@" || rc=$?
  [ "$rc" -eq 0 ] || status=failed
  [ -z "${WB_RUN_DIR:-}" ] || printf '%s\t%s\t%s\n' "$id" "$status" "$(($(wb_now_ms) - start))" >> "$WB_RUN_DIR/steps.tsv"
  return "$rc"
}

wb_build_stack() {
  local stack="$1" root="$2" project="$3" out="$4" arches="$5" arch dest count=0
  shift 5
  for arch in $arches; do count=$((count + 1)); done
  if [ "$stack" = rust ] && [ "$count" -gt 1 ]; then
    # Compile every architecture in one cargo run; the loop below then only collects.
    wb_step "all:compile" _wb_build_rust_cargo "$root" "${arches// /,}" "$@" > /dev/null || return 1
  fi
  for arch in $arches; do
    dest="$out"
    if [ -n "$out" ] && [ "$count" -gt 1 ]; then
      dest="$out/$arch"
    fi
    if [ "$stack" = flutter ]; then
      # wb_flutter stages, verifies, publishes, and records its output itself.
      wb_step "$arch:build" wb_flutter "$root" --arch "$arch" ${dest:+--out "$dest"} "$@" || return 1
    else
      wb_with_lock "build-$(wb_path_hash "$project-$arch")" \
        _wb_build_staged "$stack" "$root" "$project" "$dest" "$arch" "$@" || return 1
    fi
  done
}

_wb_build_staged() {
  local stack="$1" root="$2" project="$3" out="$4" arch="$5" hash stage f
  shift 5
  hash="$(wb_path_hash "$project")"
  [ -n "$out" ] || out="$WINBUILD_HOME/out/$(basename "$root")-$(printf '%.8s' "$hash")/$arch"
  stage="$WINBUILD_CACHE/build-stage/$hash-$arch"
  rm -rf "${stage:?}" || return 1
  mkdir -p "$stage" || return 1

  wb_step "$arch:compile" "_wb_build_$stack" "$root" "$project" "$arch" "$stage" "$@" || return 1
  if [ -n "$(find "$stage" -type f ! -iname '*.lib')" ]; then
    if [ "$stack" = inno ] || [ "$stack" = nsis ]; then
      # The installer stub has its own architecture, whatever it installs.
      wb_step "$arch:verify" wb_gate "$stage" || return 1
    else
      wb_step "$arch:verify" wb_gate "$stage" --arch "$arch" || return 1
    fi
  elif [ -n "$(ls -A "$stage")" ]; then
    # Static libraries have nothing a clean PC could fail to load.
    [ -z "${WB_RUN_DIR:-}" ] || : > "$WB_RUN_DIR/unverified"
  else
    echo "winbuild: the build succeeded but produced no Windows binaries" >&2
    return 1
  fi
  wb_publish "$stage" "$out" "$project" || return 1

  out="$(cd "$out" && pwd)" || return 1
  case "$stack" in inno|nsis) arch=- ;; esac
  wb_record_artifact "$arch" "$out"
  if [ "$stack" = dotnet ]; then
    # Everything else in a self-contained app is the .NET runtime.
    f="$(basename "${project%.*}")"
    for f in "$f.exe" "$f.dll"; do
      [ ! -f "$stage/$f" ] || wb_record_artifact "$arch" "$out/$f"
    done
  else
    for f in "$stage"/*; do
      [ ! -f "$f" ] || wb_record_artifact "$arch" "$out/$(basename "$f")"
    done
  fi
  rm -rf "${stage:?}"
}

# Copy the files named on stdin into <stage>. Two outputs with one name cannot share a folder.
_wb_build_collect() {
  local stage="$1" file
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    if [ -e "$stage/$(basename "$file")" ]; then
      echo "winbuild: two build targets are both named $(basename "$file"); give them different names" >&2
      return 1
    fi
    cp -cf "$file" "$stage/" || return 1
  done
}

# Usage: _wb_build_rust_cargo <root> <arch[,arch...]> [cargo args...]; cargo's messages on stdout.
_wb_build_rust_cargo() {
  local root="$1" arch="$2"
  shift 2
  (
    # Rust links the VC++ runtime DLL by default; use the same hybrid CRT as C++ builds.
    case "${WINBUILD_CRT:-hybrid}" in
      hybrid) export WINBUILD_EXTRA_RUSTFLAGS="-Ctarget-feature=+crt-static -Clink-arg=/DEFAULTLIB:ucrt.lib -Clink-arg=/NODEFAULTLIB:libucrt.lib ${WINBUILD_EXTRA_RUSTFLAGS:-}" ;;
      static) export WINBUILD_EXTRA_RUSTFLAGS="-Ctarget-feature=+crt-static ${WINBUILD_EXTRA_RUSTFLAGS:-}" ;;
    esac
    wb_cargo "$root" --arch "$arch" build --release --message-format json-render-diagnostics "$@"
  )
}

_wb_build_rust() {
  local root="$1" arch="$3" stage="$4" messages="$4.cargo.json"
  shift 4
  _wb_build_rust_cargo "$root" "$arch" "$@" > "$messages" || return 1
  python3 - "$messages" "$(wb_triple "$arch")" <<'PY' | _wb_build_collect "$stage"
import json, sys
for line in open(sys.argv[1], encoding="utf-8"):
    if not line.startswith("{"):
        continue
    m = json.loads(line)
    if m.get("reason") != "compiler-artifact" or "/registry/src/" in m["manifest_path"] or "/git/checkouts/" in m["manifest_path"]:
        continue
    if set(m["target"]["kind"]) & {"bin", "cdylib", "staticlib", "example"}:
        for f in m["filenames"]:
            if f"/{sys.argv[2]}/" in f and f.endswith((".exe", ".dll", ".lib")) and not f.endswith(".dll.lib"):
                print(f)
PY
}

_wb_build_cmake() {
  local root="$1" arch="$3" stage="$4" build
  shift 4
  build="$WINBUILD_CACHE/cmake/$(wb_path_hash "$root")/$arch-Release"
  wb_mark_used "$(dirname "$build")" "$root" || return 1
  # CMake's file API names the built targets, so nothing has to be guessed from the build tree.
  mkdir -p "$build/.cmake/api/v1/query" || return 1
  : > "$build/.cmake/api/v1/query/codemodel-v2"
  wb_cmake_configure "$root" "$build" --arch "$arch" --config Release -- "$@" || return 1
  wb_cmake_build "$build" || return 1
  python3 - "$build" <<'PY' | _wb_build_collect "$stage"
import json, pathlib, sys
build = pathlib.Path(sys.argv[1])
reply = build / ".cmake/api/v1/reply"
index = json.loads(sorted(reply.glob("index-*.json"))[-1].read_text())
model = json.loads((reply / index["reply"]["codemodel-v2"]["jsonFile"]).read_text())
images, archives = [], []
for ref in model["configurations"][0]["targets"]:
    target = json.loads((reply / ref["jsonFile"]).read_text())
    files = [build / a["path"] for a in target.get("artifacts", [])]
    if target["type"] in ("EXECUTABLE", "SHARED_LIBRARY", "MODULE_LIBRARY"):
        # A module may be named .pyd, .node, .scr, ...; only the by-products are left out.
        images += [f for f in files if f.suffix.lower() not in (".lib", ".pdb", ".exp", ".ilk", ".manifest")]
    elif target["type"] == "STATIC_LIBRARY":
        archives += files
# Targets left out of the default build (EXCLUDE_FROM_ALL) are listed but do not exist.
images = [f for f in images if f.is_file()]
archives = [f for f in archives if f.is_file()]
print("\n".join(str(f) for f in images or archives))
if images and archives:
    print("winbuild: warning: static libraries are not copied when the project also builds programs or DLLs: "
          + ", ".join(sorted(str(f) for f in archives)), file=sys.stderr)
PY
}

_wb_build_dotnet() {
  local project="$2" arch="$3" stage="$4"
  shift 4
  wb_dotnet_publish "$project" "$arch" "$stage" "$@"
}

_wb_build_inno() {
  local project="$2" stage="$4"
  shift 4
  WB_RUN_DIR="" wb_inno "$project" /Qp "/O$stage" "$@"
}

_wb_build_nsis() {
  local project="$2" stage="$4"
  shift 4
  WB_RUN_DIR="" wb_nsis "$project" "/O$stage" "$@"
}
