# winbuild NSIS module. Source this after lib/env.sh.
# Usage:
#   wb_nsis <script.nsi> [/DName=Value ...] [/O<out-dir>] [other makensis options]
#
# Runs the native macOS makensis, so no Wine. With /O<out-dir>, the installer appears there
# only after makensis succeeded, under the file name of the script's OutFile. Without it,
# OutFile alone decides where the installer goes.

# makensis with the environment it needs. Usage: wb_nsis_run <makensis args...>
wb_nsis_run() {
  local bin data
  bin="$(wb_find_bin makensis)" || {
    echo "winbuild: makensis not found on PATH; install it with: brew install makensis" >&2
    return 1
  }
  (
    # A Homebrew bottle poured outside /opt/homebrew still looks for its data there.
    data="$(dirname "$(dirname "$(readlink -f "$bin")")")/share/nsis"
    [ -n "${NSISDIR:-}" ] || [ ! -d "$data" ] || export NSISDIR="$data"
    # Without a UTF-8 locale makensis rejects Korean text in scripts.
    case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
      *[Uu][Tt][Ff]*) ;;
      *) export LC_ALL=en_US.UTF-8 ;;
    esac
    exec "$bin" "$@"
  )
}

# The installer's name according to the compile's own -V4 output, where every OutFile is echoed
# with its final value. Returns 3 when the output cannot tell: the script silenced makensis at the
# end, or no OutFile of its own shows, which may be one hidden between !verbose push and pop.
# Usage: _wb_nsis_name_from_log <log>
_wb_nsis_name_from_log() {
  python3 - "$1" <<'PY'
import re, sys
found = [line for line in open(sys.argv[1], encoding="utf-8", errors="surrogateescape", newline="\n")
         if line.startswith('OutFile: "')]
# Our own override comes last. Without its echo, a later OutFile may be hidden too.
if len(found) < 2 or not found[-1].endswith('/installer.exe"\n'):
    sys.exit(3)
if found[-2].endswith('"\n'):
    name = re.split(r"[\\/]", found[-2][len('OutFile: "'):-2])[-1]  # the folder is replaced by ours
else:
    sys.exit("winbuild: the OutFile name contains a line break")
sys.stdout.buffer.write(name.encode("utf-8", "surrogateescape"))
PY
}

# The same name from a preprocessor pass, for when the compile does not show it. The preprocessed
# text is the script with every ${...} expanded, /D secrets included: it must not reach the log.
# Usage: _wb_nsis_name_from_source <work-dir> <script> [makensis options...]
_wb_nsis_name_from_source() {
  local work="$1" script="$2"
  shift 2
  if ! wb_nsis_run "$@" -V2 -PPO "$script" > "$work/preprocessed" 2>/dev/null; then
    echo "winbuild: makensis could not preprocess the script to find its OutFile" >&2
    return 1
  fi
  python3 - "$work/preprocessed" "$script" <<'PY'
import pathlib, re, sys
name = ""
command = re.compile(r"""\s*outfile\s+(?:(["'`])((?:\$\\.|(?!\1).)*)\1|([^\s;#]+))""", re.I)
for line in open(sys.argv[1], encoding="utf-8", errors="surrogateescape"):
    # The preprocessor keeps some comments, or the tail of one that started lines earlier.
    line = re.sub(r"^.*?\*/", " ", re.sub(r"/\*.*?\*/", " ", line))
    m = command.match(line)
    if m:
        value = re.sub(r"""\$\\(["'`])""", r"\1", m.group(2) if m.group(1) else m.group(3))
        if "$\\" in value:
            sys.exit("winbuild: cannot read the OutFile name that !verbose hides from the compile: " + value)
        name = re.split(r"[\\/]", value)[-1]
name = name or pathlib.Path(sys.argv[2]).stem + ".exe"
sys.stdout.buffer.write(name.encode("utf-8", "surrogateescape"))
PY
}

# Compiles <script> to <work-dir>/installer.exe and prints the installer's name on stdout; the
# log goes to stderr. Name and content come from one run, so a script whose values change from
# run to run (build counter, clock) cannot be published under another build's name.
# Usage: _wb_nsis_compile <work-dir> <script> [makensis options...]
_wb_nsis_compile() {
  local work="$1" script="$2" option verbosity=2 status=0 name again
  shift 2
  for option in "$@"; do
    case "$option" in -V[0-4]) verbosity="${option#-V}" ;; esac
  done
  # After the script, -XOutFile overrides every OutFile in it.
  local override="-XOutFile \"$work/installer.exe\""

  if ! wb_nsis_run -V2 "$@" -V4 "$script" "$override" > "$work/log" 2>&1; then
    # -V4 output echoes every command with its values, secrets included. For the log, fail once
    # more at the caller's verbosity, which says only what is wrong and where.
    if wb_nsis_run -V2 "$@" "$script" "$override" > "$work/log" 2>&1; then
      echo "winbuild: makensis failed, then succeeded when run again; the script is not repeatable" >&2
    elif grep -q '^Error in script ' "$work/log"; then
      cat "$work/log" >&2
    else
      # An unclosed block swallows our override, which makensis then blames.
      sed -E 's/^Error: command OutFile not valid in (.*)$/Error: a \1 is not closed at the end of the script/' "$work/log" >&2
    fi
    echo "winbuild: makensis failed" >&2
    return 1
  fi
  if [ "$verbosity" = 4 ]; then
    cat "$work/log" >&2
  elif [ "$verbosity" -ge 2 ]; then
    grep -E '^warning[ :]' "$work/log" >&2
  fi

  name="$(_wb_nsis_name_from_log "$work/log")" || status=$?
  if [ "$status" -eq 3 ]; then
    name="$(_wb_nsis_name_from_source "$work" "$script" "$@")" || return 1
    again="$(_wb_nsis_name_from_source "$work" "$script" "$@")" || return 1
    if [ "$name" != "$again" ]; then
      echo "winbuild: OutFile changes on every makensis run ($name, then $again), and !verbose hides the compiled name; remove that !verbose or pass the changing value with /DNAME=value" >&2
      return 1
    fi
  elif [ "$status" -ne 0 ]; then
    return 1
  fi
  printf '%s' "$name"
}

wb_nsis() {
  if [ "$#" -lt 1 ]; then
    echo "usage: wb_nsis <script.nsi> [/DName=Value ...] [/O<out-dir>]" >&2
    return 2
  fi
  local script="$1" out="" logfile="" option
  shift
  if [ ! -f "$script" ]; then
    echo "winbuild: nsi script not found: $script" >&2
    return 1
  fi
  script="$(cd "$(dirname "$script")" && pwd)/$(basename "$script")"

  # makensis on macOS takes only the "-" form, and reads any other argument as one more script.
  local -a options=()
  while [ "$#" -gt 0 ]; do
    option="$1"
    shift
    case "$option" in
      /O?*)
        [ -z "$logfile" ] || { echo "winbuild: unknown option '-O' for makensis together with /O<out-dir> (it takes the log away); drop one of them" >&2; return 2; }
        out="${option#/O}"
        continue ;;
      -O*)
        [ -z "$out" ] || { echo "winbuild: unknown option '-O' for makensis together with /O<out-dir> (it takes the log away); drop one of them" >&2; return 2; }
        logfile="$option" ;;
      /[Dd]*|/[Xx]*|/[Vv][0-4]|/WX|/NOCD|/NOCONFIG|/INPUTCHARSET) option="-${option#/}" ;;
      -*) ;;
      *) echo "winbuild: unknown option '$option' for makensis" >&2; return 2 ;;
    esac
    options+=("$option")
    if [ "$option" = -INPUTCHARSET ] && [ "$#" -gt 0 ]; then
      options+=("$1")
      shift
    fi
  done

  # Order matters to makensis: without /O our verbosity comes first so the caller's wins, and -D
  # must precede the script. With /O the log gets the warnings, or everything after /V4.
  if [ -z "$out" ]; then
    wb_nsis_run -V2 ${options[@]+"${options[@]}"} "$script" && return
    echo "winbuild: makensis failed" >&2
    return 1
  fi
  mkdir -p "$out" || return 1
  out="$(cd "$out" && pwd)" || return 1
  (
    # Not under <out-dir>: makensis would expand a "${...}" or "$%...%" in that path.
    work="$(mktemp -d "${TMPDIR:-/tmp}/wb-nsis.XXXXXX")" || exit 1
    trap 'rm -rf "$work"' EXIT
    trap 'exit 143' INT TERM HUP # so that an interrupted build removes $work too
    name="$(_wb_nsis_compile "$work" "$script" ${options[@]+"${options[@]}"})" || exit 1
    [ -f "$work/installer.exe" ] || { echo "winbuild: makensis succeeded but wrote no output" >&2; exit 1; }
    mv -f "$work/installer.exe" "$out/$name" || exit 1
    echo "winbuild: wrote $out/$name" >&2
    wb_record_artifact - "$out/$name"
  )
}
