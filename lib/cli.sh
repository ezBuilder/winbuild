# winbuild command line. Sourced by bin/winbuild after lib/env.sh.
#
# WB_COMMANDS is the only list of commands: help, dispatch, and suggestions read it.
# With --json, stdout is exactly one result object (schema/winbuild.result.v1.json) and all
# tool output goes to $WINBUILD_HOME/logs/<run-id>/output.log.

# name|arguments|description
WB_COMMANDS='build|[dir|project-file] [--arch x64,arm64] [--stack S] [--out DIR] [-- tool args]|detect the project, build it, verify the output
detect|[dir|project-file] [--stack S]|show how a project would be built, without building
doctor||check the toolchain and what this machine or sandbox allows
bootstrap|[--accept-license]|install or repair the toolchain under ~/.winbuild
gc|[--dry-run] [--days N]|free disk space: downloads, unused tools, caches of old projects
verify|<dir|file...> [--arch A] [--flutter]|check that binaries can start on a clean PC
test|<folder|program.exe|setup.exe> [--arch x64|arm64] [--run app.exe] [--seconds N]|upload a build to GitHub Actions and run it on real Windows
sign|<dir|file...>|Authenticode-sign with WINBUILD_SIGN_CERT / WINBUILD_SIGN_PASS or WINBUILD_SIGN_COMMAND
logs|[run-id] [--tail N]|show errors and the end of a build log (default: last run)
explain|<CODE>|explain an error code
flutter|<app-dir> [--arch x64|arm64] [--out DIR] [flutter build options]|Flutter release build
cargo|<crate-dir> [--arch x64,x86,arm64] [cargo args]|any cargo command for a Windows target
cmake|[dir] [--arch A] [--out DIR] [-- cmake args]|same as build --stack cmake
dotnet|[dir|project] [--arch A] [--out DIR] [-- publish args]|same as build --stack dotnet
gen-snapshot|[app-dir] [--arch x64,arm64]|build the Windows AOT compiler of Flutter for macOS, so Flutter builds need no Wine
inno|<script.iss> [/DName=Value...] [/O<out-dir>]|compile an Inno Setup script
nsis|<script.nsi> [/DName=Value...] [/O<out-dir>]|compile an NSIS script (native makensis, no Wine)'

# Your own multi-step builds: <name>.sh in this folder becomes `winbuild <name>`, for names of
# letters, digits, "-", and "_". It stops at the first command that fails, and may source the
# modules in $WINBUILD_ROOT/lib, env.sh first. "# Recipe: text" is its line in help, and
# "# Needs: wine" checks for Wine before it starts.
: "${WINBUILD_RECIPES:=$WINBUILD_HOME/recipes}"

wb_cli_main() {
  WB_MODE=text
  WB_ARGS=()
  WB_TMP=""
  WB_REPORTED=0
  trap _wb_cli_on_exit EXIT
  local arg command passthrough=0
  # --json is a global option, but anything after -- belongs to the underlying tool.
  for arg in "$@"; do
    [ "$arg" != -- ] || passthrough=1
    if [ "$arg" = --json ] && [ "$passthrough" -eq 0 ]; then
      WB_MODE=json
    else
      WB_ARGS+=("$arg")
    fi
  done
  set -- ${WB_ARGS[@]+"${WB_ARGS[@]}"}
  # What the caller can type to reach this script again.
  WB_SELF=winbuild
  if [ "$(readlink -f "$(command -v winbuild 2>/dev/null || true)" 2>/dev/null || true)" != "$WINBUILD_ROOT/bin/winbuild" ]; then
    WB_SELF="$(python3 -c 'import shlex, sys; print(shlex.quote(sys.argv[1]))' "$WINBUILD_ROOT/bin/winbuild")"
  fi
  export WB_SELF
  command="${1:-help}"
  [ "$#" -eq 0 ] || shift
  # The same command again, for callers that must repeat it. --json goes before any "--".
  WB_RERUN=(winbuild "$command")
  [ "$WB_MODE" = text ] || WB_RERUN+=(--json)
  WB_RERUN+=("$@")
  case "$command" in
    help|-h|--help) _wb_cli_help; return 0 ;;
  esac
  if ! grep -Fqx -- "$command" <<< "$(_wb_cli_names)"; then
    _wb_cli_unknown "$command"
  fi
  for arg in "$@"; do
    case "$arg" in
      --) break ;;
      -h|--help) _wb_cli_help "$command"; return 0 ;;
    esac
  done
  if grep -Fqx -- "$command" <<< "$(_wb_cli_builtin_names)"; then
    "_wb_cmd_$(printf '%s' "$command" | tr - _)" "$@"
  else
    _wb_cli_recipe "$command" "$@"
  fi
}

_wb_cli_names() { _wb_cli_builtin_names; _wb_cli_recipe_table | cut -d'|' -f1; }
_wb_cli_builtin_names() { printf '%s\n' "$WB_COMMANDS" | cut -d'|' -f1; }

# The user's recipes in the form of WB_COMMANDS. A built-in command of the same name wins.
_wb_cli_recipe_table() {
  local script name text
  for script in "$WINBUILD_RECIPES"/*.sh; do
    [ -f "$script" ] || continue
    name="$(basename "$script" .sh)"
    case "$name" in help|-*|*[!A-Za-z0-9_-]*) continue ;; esac
    ! grep -Fqx -- "$name" <<< "$(_wb_cli_builtin_names)" || continue
    text="$(sed -n 's/^# Recipe: *//p' "$script" | head -n 1 | tr '|' '/')"
    printf '%s|[args]|recipe: %s\n' "$name" "${text:-$script}"
  done
}

_wb_cli_help() {
  if [ "$WB_MODE" = json ]; then
    _wb_cli_report emit --command=help "--help-text=$(_wb_cli_help_text "$@")"
  else
    _wb_cli_help_text "$@"
  fi
}

_wb_cli_help_text() {
  local only="${1:-}" name arguments text
  if [ -z "$only" ]; then
    echo "winbuild: build Windows software on macOS without a VM."
    echo
    echo "usage: winbuild <command> [args] [--json]"
    echo
  fi
  # The description is the last field: the arguments may contain "|" themselves.
  while IFS= read -r text; do
    name="${text%%|*}"
    arguments="${text#*|}"
    arguments="${arguments%|*}"
    [ -z "$only" ] || [ "$only" = "$name" ] || continue
    printf '  winbuild %s\n      %s\n' "$name${arguments:+ $arguments}" "${text##*|}"
  done <<< "$WB_COMMANDS$(printf '\n'; _wb_cli_recipe_table)"
}

# Print a result and return its exit code. If the reporter itself fails it prints nothing, and
# _wb_cli_on_exit answers instead.
_wb_cli_report() {
  local out rc=0
  out="$(python3 "$WINBUILD_ROOT/lib/cli_report.py" "$WB_MODE" "$@")" || rc=$?
  if [ -n "$out" ]; then
    WB_REPORTED=1
    printf '%s\n' "$out"
  fi
  return "$rc"
}

# A caller that asked for JSON always gets an object, even if winbuild itself breaks.
_wb_cli_on_exit() {
  local rc=$?
  [ -z "$WB_TMP" ] || rm -f "$WB_TMP"
  if [ "$rc" -ne 0 ] && [ "$WB_REPORTED" -eq 0 ]; then
    _wb_cli_report emit --command=winbuild --code=WB_INTERNAL "--message=winbuild stopped unexpectedly (status $rc)" || true
    exit 1
  fi
}

# Create the temp file that _wb_cli_on_exit removes.
_wb_cli_tmp() { WB_TMP="$(mktemp "${TMPDIR:-/tmp}/winbuild.XXXXXX")"; }

# Print a failure that happened before any tool ran, and exit. Usage: <command> <CODE> <message> [next...]
_wb_cli_fail() {
  local command="$1" code="$2" message="$3" step rc=0
  local -a args=()
  shift 3
  for step in "$@"; do args+=("--next=$step"); done
  _wb_cli_report emit "--command=$command" "--code=$code" "--message=$message" ${args[@]+"${args[@]}"} || rc=$?
  exit "$rc"
}

_wb_cli_unknown() {
  local guess
  guess="$(_wb_cli_names | python3 -c '
import difflib, sys
print("\n".join("winbuild " + m for m in difflib.get_close_matches(sys.argv[1], sys.stdin.read().split(), 2)))' "$1")"
  if [ -n "$guess" ]; then
    local -a next=()
    while IFS= read -r guess; do next+=("$guess"); done <<< "$guess"
    _wb_cli_fail "$1" WB_USAGE "unknown command '$1'" "${next[@]}"
  fi
  _wb_cli_fail "$1" WB_USAGE "unknown command '$1'" "winbuild help"
}

_wb_cli_rerun() { python3 -c 'import shlex, sys; print(" ".join(map(shlex.quote, sys.argv[1:])))' "${WB_RERUN[@]}"; }

# Fail at once, with what to do about it, when Wine cannot run here, is not installed, or is broken.
# Usage: <command> [other commands that help...]
_wb_cli_need_wine() {
  local command="$1"
  shift
  wb_x86_runs \
    || _wb_cli_fail "$command" WB_TOOL_MISSING "this build needs Wine, and Wine needs Rosetta, which is not available; macOS 27 is the last version that can install it" "$@" "softwareupdate --install-rosetta"
  wb_sandbox_allows_wine \
    || _wb_cli_fail "$command" WB_SANDBOX_BLOCKED "this sandbox does not allow Wine to start, and this build needs it; run the command outside the sandbox" "$(_wb_cli_rerun)" "$@"
  # bootstrap leaves it out where it cannot run.
  [ -x "$WINBUILD_WINE_BIN/wine" ] \
    || _wb_cli_fail "$command" WB_TOOL_MISSING "this build needs Wine, which is not installed" "winbuild bootstrap --json" "$@"
  wb_wine_version >/dev/null \
    || _wb_cli_fail "$command" WB_TOOL_MISSING "this build needs Wine, which is installed under $WINBUILD_HOME/wine but does not start; the project is not at fault. bootstrap installs Wine again; if it then warns that Wine still does not start, this build cannot run on this Mac" "winbuild bootstrap --json" "$@"
}

# Flutter builds need Wine only while the macOS gen_snapshot is not installed.
# Usage: <command> <app-dir> <arch...>
_wb_cli_need_flutter_aot() {
  local command="$1" app="$2" arch root fix=""
  shift 2
  # shellcheck source=./flutter_sdk.sh
  . "$WINBUILD_ROOT/lib/flutter_sdk.sh"
  root="$(wb_flutter_root "$app" 2>/dev/null)" || root=""
  for arch in "$@"; do
    ! wb_gen_snapshot_path "$root" "$arch" >/dev/null 2>&1 || continue
    # Name the app: it may use another Flutter SDK than the one on PATH.
    if [ "${WINBUILD_GEN_SNAPSHOT:-}" != wine ]; then
      fix="winbuild gen-snapshot $(python3 -c 'import os, shlex, sys; print(shlex.quote(os.path.abspath(sys.argv[1])))' "$app")"
    fi
    _wb_cli_need_wine "$command" ${fix:+"$fix"}
    return 0
  done
}

# Run a build function with its output in a log and turn the outcome into a result.
# Usage: _wb_cli_run <command> <verified|unverified> <function> [args...]
# "verified": success implies wb_gate passed.
_wb_cli_run() {
  local command="$1" verified="$2" start rc job
  local -a report=()
  shift 2
  _wb_cli_prune_logs # before this run's folder exists, so it can never be the one removed
  WB_RUN_DIR="$WINBUILD_HOME/logs/$(date +%Y%m%d-%H%M%S)-$$"
  if ! mkdir -p "$WB_RUN_DIR" 2>/dev/null; then
    _wb_cli_fail "$command" WB_SANDBOX_BLOCKED "cannot write to $WINBUILD_HOME; allow it or run the command outside the sandbox" "$(_wb_cli_rerun)"
  fi
  export WB_RUN_DIR
  ln -sfn "$WB_RUN_DIR" "$WINBUILD_HOME/logs/last"
  start="$(wb_now_ms)"
  _wb_cli_jobserver_start

  # Own process group, so an interrupt reaches every tool; no stdin, so nothing can prompt.
  # Bash reports a harmless setpgid race on its own stderr; the tools write to fd 4 instead.
  exec 4>&2
  { set -m
  (
    set +m
    # Builds yield to whatever else the machine is doing; on an idle machine this costs nothing.
    [ "${WINBUILD_NICE:-10}" = 0 ] || sh -c 'renice "$1" "$PPID"' _ "${WINBUILD_NICE:-10}" >/dev/null 2>&1 || true
    _wb_cli_guarded() {
      local status=0
      "$@" || status=$?
      echo "$status" > "$WB_RUN_DIR/rc"
    }
    if [ "$WB_MODE" = json ]; then
      _wb_cli_guarded "$@" > "$WB_RUN_DIR/output.log" 2>&1
    else
      _wb_cli_guarded "$@" 2>&1 | tee "$WB_RUN_DIR/output.log" >&4
    fi
  ) < /dev/null &
  job=$!
  set +m; } 2>/dev/null
  exec 4>&-
  trap 'WB_INTERRUPTED=1; kill -TERM -- "-$job" 2>/dev/null || kill -TERM "$job" 2>/dev/null' INT TERM HUP
  WB_INTERRUPTED=0
  while kill -0 "$job" 2>/dev/null; do wait "$job" 2>/dev/null || true; done
  if [ "$WB_INTERRUPTED" -eq 1 ]; then
    # Its first process is gone, but others may still clean up, and what they report belongs in
    # the result.
    for _ in $(seq 75); do kill -0 -- "-$job" 2>/dev/null || break; sleep 0.2; done
  fi
  trap - INT TERM HUP
  _wb_cli_jobserver_stop

  rc="$(cat "$WB_RUN_DIR/rc" 2>/dev/null || echo 143)"
  [ "$WB_INTERRUPTED" -eq 0 ] || rc=143
  if [ "$verified" = unverified ] || [ -f "$WB_RUN_DIR/unverified" ]; then
    report+=(--unverified)
  fi
  _wb_cli_report finish "--command=$command" "--run-dir=$WB_RUN_DIR" "--rc=$rc" "--ms=$(($(wb_now_ms) - start))" \
    ${report[@]+"${report[@]}"} -- "${WB_RERUN[@]}" || exit $?
  exit 0
}

# Let all winbuild runs on this machine share one pool of compile jobs (lib/jobserver.py).
# WINBUILD_JOBS sets its size; 0 leaves every tool to its own default.
_wb_cli_jobserver_start() {
  local cores jobs ready=""
  WB_JOBSERVER_PID=""
  cores="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
  jobs="${WINBUILD_JOBS:-$((cores > 3 ? cores - 2 : cores))}"
  case "$jobs" in 0|*[!0-9]*) return 0 ;; esac
  mkdir -p "$WINBUILD_HOME/run" || return 0
  exec 5< <(exec python3 "$WINBUILD_ROOT/lib/jobserver.py" "$WINBUILD_HOME/run" "$jobs" 2>/dev/null)
  read -r -t 5 ready <&5 || true
  exec 5<&-
  case "$ready" in
    "ready "*)
      WB_JOBSERVER_PID="${ready#ready }"
      export WB_JOBSERVER="$WINBUILD_HOME/run/jobs.fifo"
      ;;
  esac
}

_wb_cli_jobserver_stop() {
  [ -z "$WB_JOBSERVER_PID" ] || kill "$WB_JOBSERVER_PID" 2>/dev/null || true
}

# Keep the newest 50 runs and any that are still going. Only folders named like a run id
# (date-time-pid) are considered.
_wb_cli_prune_logs() {
  local old
  [ -d "$WINBUILD_HOME/logs" ] || return 0
  (cd "$WINBUILD_HOME/logs" && ls -1d [0-9]*-[0-9]*-[0-9]* 2>/dev/null) | sort -r | tail -n +51 | while IFS= read -r old; do
    if [ -f "$WINBUILD_HOME/logs/$old/rc" ] || ! kill -0 "${old##*-}" 2>/dev/null; then
      rm -rf "${WINBUILD_HOME:?}/logs/${old:?}" 2>/dev/null || true
    fi
  done || true
}

_wb_cmd_build() { _wb_cli_build build "$@"; }
_wb_cmd_cmake() { _wb_cli_build cmake --stack cmake "$@"; }
_wb_cmd_dotnet() { _wb_cli_build dotnet --stack dotnet "$@"; }

_wb_cli_build() {
  local command="$1" path="" stack="" out="" arches="x64" arch rc=0
  local -a extra=() options=()
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --arch|--stack|--out)
        [ "$#" -ge 2 ] || _wb_cli_fail "$command" WB_USAGE "$1 requires a value"
        case "$1" in
          --arch) arches="$(printf '%s' "$2" | tr ',' ' ')" ;;
          --stack) stack="$2" ;;
          --out) out="$2" ;;
        esac
        [ "$1" = --stack ] || options+=("$1" "$2")
        shift 2
        ;;
      --arch=*|--stack=*|--out=*) set -- "${1%%=*}" "${1#*=}" "${@:2}" ;;
      --) shift; extra=("$@"); break ;;
      -*) _wb_cli_fail "$command" WB_USAGE "unknown option '$1'; put options for the build tool after --" "winbuild help" ;;
      *)
        [ -z "$path" ] || _wb_cli_fail "$command" WB_USAGE "only one project can be built at a time (got '$path' and '$1')"
        path="$1"
        shift
        ;;
    esac
  done

  [ -n "${arches// /}" ] || _wb_cli_fail "$command" WB_USAGE "--arch requires a value"
  for arch in ${extra[@]+"${extra[@]}"}; do
    if [ "$arch" = --json ]; then
      WB_MODE=json # no build tool takes it, so the caller meant ours
      _wb_cli_fail "$command" WB_USAGE "--json must come before --, because everything after it goes to the build tool"
    fi
  done

  _wb_cli_tmp
  if ! python3 "$WINBUILD_ROOT/lib/detect.py" "${path:-.}" "$stack" "${#options[@]}" \
    ${options[@]+"${options[@]}"} ${extra[@]+"${extra[@]}"} > "$WB_TMP"; then
    _wb_cli_report detected "--command=$command" "--file=$WB_TMP" || rc=$?
    exit "$rc"
  fi
  local root project supported
  # "-" keeps the last line from vanishing when a stack has no architectures (installers).
  { IFS= read -r stack; IFS= read -r root; IFS= read -r project; IFS= read -r supported; } < <(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
print("\n".join([d["stack"], d["root"], d["project"], " ".join(d["arches"]) or "-"]))' "$WB_TMP")
  if [ "$supported" = - ]; then
    supported="$arches"
    arches="${arches%% *}" # one installer, whatever architectures it installs
  fi
  for arch in $arches; do
    case " $supported " in
      *" $arch "*) ;;
      *) _wb_cli_fail "$command" WB_USAGE "$stack builds support ${supported// /, }, not '$arch'" ;;
    esac
  done

  if [ "$stack" = inno ] || [ "$stack" = nsis ]; then
    for arch in ${extra[@]+"${extra[@]}"}; do
      case "$stack $arch" in
        # makensis also has -O<file>, which would take the diagnostics out of the log.
        "inno /O"*|"nsis /O"*|"nsis -O"*) _wb_cli_fail "$command" WB_USAGE "use --out instead of $arch, so the installer can be verified before it is published" ;;
      esac
    done
  fi

  case "$stack" in
    # shellcheck disable=SC2086 # one word per architecture
    flutter) _wb_cli_need_flutter_aot "$command" "$root" $arches ;;
    inno) _wb_cli_need_wine "$command" ;;
  esac
  # shellcheck source=./build.sh
  . "$WINBUILD_ROOT/lib/build.sh"
  _wb_cli_run "$command" verified wb_build_stack "$stack" "$root" "$project" "$out" "$arches" ${extra[@]+"${extra[@]}"}
}

_wb_cmd_detect() {
  local path="" stack="" rc=0
  _wb_cli_tmp
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --stack=*) stack="${1#*=}"; shift ;;
      --stack)
        [ "$#" -ge 2 ] || _wb_cli_fail detect WB_USAGE "--stack requires a value"
        stack="$2"
        shift 2
        ;;
      -*) _wb_cli_fail detect WB_USAGE "unknown option '$1'" ;;
      *)
        [ -z "$path" ] || _wb_cli_fail detect WB_USAGE "usage: winbuild detect [dir|project-file] [--stack S]"
        path="$1"
        shift
        ;;
    esac
  done
  python3 "$WINBUILD_ROOT/lib/detect.py" "${path:-.}" "$stack" 0 > "$WB_TMP" || true
  _wb_cli_report detected --command=detect "--file=$WB_TMP" || rc=$?
  exit "$rc"
}

_wb_cmd_doctor() {
  local rc=0
  # shellcheck source=./doctor.sh
  . "$WINBUILD_ROOT/lib/doctor.sh"
  if [ "$WB_MODE" = text ]; then
    WB_REPORTED=1
    wb_doctor || rc=4
    exit "$rc"
  fi
  _wb_cli_tmp
  WB_DOCTOR_ROWS="$WB_TMP" wb_doctor > /dev/null 2>&1 || true
  _wb_cli_report doctor "--file=$WB_TMP" || rc=$?
  exit "$rc"
}

_wb_cmd_bootstrap() {
  local arg
  for arg in "$@"; do
    [ "$arg" = --accept-license ] || _wb_cli_fail bootstrap WB_USAGE "unknown option '$arg'" "winbuild bootstrap --help"
  done
  # shellcheck source=./bootstrap.sh
  . "$WINBUILD_ROOT/lib/bootstrap.sh"
  # Asked here and not only in wb_bootstrap, so the answer is the command itself, without a log.
  [ "$#" -gt 0 ] || _wb_ms_terms_settled \
    || _wb_cli_fail bootstrap WB_CONSENT_REQUIRED "$(_wb_ms_terms_message)" "$(_wb_cli_rerun) --accept-license"
  _wb_cli_run bootstrap unverified wb_bootstrap "$@"
}

_wb_cmd_gc() {
  # shellcheck source=./gc.sh
  . "$WINBUILD_ROOT/lib/gc.sh"
  _wb_cli_run gc unverified wb_gc "$@"
}

_wb_cmd_verify() {
  [ "$#" -gt 0 ] || _wb_cli_fail verify WB_USAGE "usage: winbuild verify <dir|file...> [--arch A] [--flutter]"
  # shellcheck source=./verify.sh
  . "$WINBUILD_ROOT/lib/verify.sh"
  if [ -d "$1" ]; then
    _wb_cli_run verify verified wb_gate "$@"
  fi
  [ -e "$1" ] || _wb_cli_fail verify WB_PROJECT_NOT_FOUND "no such file or folder: $1"
  _wb_cli_run verify unverified wb_verify "$@"
}

_wb_cmd_test() {
  [ "$#" -gt 0 ] || _wb_cli_fail test WB_USAGE "usage: winbuild test <folder|program.exe|setup.exe> [--arch x64|arm64] [--run app.exe] [--seconds N]"
  # shellcheck source=./windows_test.sh
  . "$WINBUILD_ROOT/lib/windows_test.sh"
  # "verified" stands for the checks of wb_gate, which are stricter than one machine that works.
  _wb_cli_run test unverified wb_windows_test "$@"
}

_wb_cmd_sign() {
  [ "$#" -gt 0 ] || _wb_cli_fail sign WB_USAGE "usage: winbuild sign <dir|file...>"
  # shellcheck source=./sign.sh
  . "$WINBUILD_ROOT/lib/sign.sh"
  # An explicit request to sign must not succeed by skipping.
  export WINBUILD_SIGN_REQUIRED=1
  _wb_cli_run sign unverified _wb_cli_sign "$@"
}

_wb_cli_sign() {
  local f
  wb_sign "$@" || return 1
  for f in ${WB_SIGNED[@]+"${WB_SIGNED[@]}"}; do wb_record_artifact - "$f"; done
}

_wb_cmd_logs() {
  local id=last rc=0
  local -a args=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --tail)
        case "${2:-}" in
          ''|*[!0-9]*) _wb_cli_fail logs WB_USAGE "--tail requires a number" ;;
        esac
        args+=("--tail=$2")
        shift 2
        ;;
      -*|*/*) _wb_cli_fail logs WB_USAGE "usage: winbuild logs [run-id] [--tail N]" ;;
      *) id="$1"; shift ;;
    esac
  done
  [ -f "$WINBUILD_HOME/logs/$id/output.log" ] || _wb_cli_fail logs WB_USAGE "no log for run '$id' under $WINBUILD_HOME/logs"
  _wb_cli_report logs "--run-dir=$(cd "$WINBUILD_HOME/logs/$id" && pwd -P)" ${args[@]+"${args[@]}"} || rc=$?
  exit "$rc"
}

_wb_cmd_explain() {
  local rc=0
  [ "$#" -eq 1 ] || _wb_cli_fail explain WB_USAGE "usage: winbuild explain <CODE>"
  _wb_cli_report explain "--code=$1" || rc=$?
  exit "$rc"
}

_wb_cmd_flutter() {
  [ "$#" -gt 0 ] || _wb_cli_fail flutter WB_USAGE "usage: winbuild flutter <app-dir> [options]"
  # shellcheck source=./flutter.sh
  . "$WINBUILD_ROOT/lib/flutter.sh"
  _wb_cli_need_flutter_aot flutter "$1" "$(_wb_cli_arch_option "$@")"
  _wb_cli_run flutter verified wb_flutter "$@"
}

# The value of --arch among the arguments of a Flutter build.
_wb_cli_arch_option() {
  local arch=x64
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --arch) arch="${2:-}" ;;
      --arch=*) arch="${1#*=}" ;;
    esac
    shift
  done
  printf '%s\n' "$arch"
}

_wb_cmd_gen_snapshot() {
  case "${1:-}" in
    ''|-*) ;;
    *) [ -d "$1" ] || _wb_cli_fail gen-snapshot WB_PROJECT_NOT_FOUND "no such folder: $1" ;;
  esac
  # shellcheck source=./flutter_sdk.sh
  . "$WINBUILD_ROOT/lib/flutter_sdk.sh"
  _wb_cli_run gen-snapshot unverified wb_gen_snapshot "$@"
}

_wb_cmd_cargo() {
  [ "$#" -gt 0 ] || _wb_cli_fail cargo WB_USAGE "usage: winbuild cargo <crate-dir> [--arch A] [cargo args]"
  # shellcheck source=./rust.sh
  . "$WINBUILD_ROOT/lib/rust.sh"
  _wb_cli_run cargo unverified wb_cargo "$@"
}

_wb_cmd_inno() {
  [ "$#" -gt 0 ] || _wb_cli_fail inno WB_USAGE "usage: winbuild inno <script.iss> [/DName=Value...] [/O<out-dir>]"
  # shellcheck source=./inno.sh
  . "$WINBUILD_ROOT/lib/inno.sh"
  _wb_cli_need_wine inno
  _wb_cli_run inno unverified wb_inno "$@"
}

_wb_cmd_nsis() {
  [ "$#" -gt 0 ] || _wb_cli_fail nsis WB_USAGE "usage: winbuild nsis <script.nsi> [/DName=Value...] [/O<out-dir>]"
  # shellcheck source=./nsis.sh
  . "$WINBUILD_ROOT/lib/nsis.sh"
  _wb_cli_run nsis unverified wb_nsis "$@"
}

_wb_cli_recipe() {
  local name="$1" script="$WINBUILD_RECIPES/$1.sh"
  shift
  ! grep -qx '# Needs: wine' "$script" || _wb_cli_need_wine "$name"
  _wb_cli_run "$name" unverified bash -e -o pipefail "$script" "$@"
}
