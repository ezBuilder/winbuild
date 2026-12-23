# winbuild .NET publisher. Source this after lib/env.sh.
# Usage: wb_dotnet_publish <project-file> <arch> <out-dir> [dotnet publish args...]
#
# Console, WinForms, and WPF projects publish from macOS with the plain SDK. The output is
# self-contained unless the caller says otherwise: a PC without the .NET runtime cannot start
# a framework-dependent exe.
wb_dotnet_publish() {
  local project="$1" arch="$2" out="$3" arg self_contained=1
  shift 3
  if ! command -v dotnet >/dev/null 2>&1; then
    echo "winbuild: dotnet not found in PATH (install with: brew install dotnet)" >&2
    return 1
  fi
  local -a args=(publish "$project" -c Release -r "win-$arch" -o "$out" -p:EnableWindowsTargeting=true --nologo)
  for arg in "$@"; do
    case "$arg" in
      --self-contained|--self-contained=*|--no-self-contained|--sc|-p:SelfContained=*|-p:PublishAot=*) self_contained=0 ;;
    esac
  done
  [ "$self_contained" -eq 0 ] || args+=(--self-contained true)
  # Diagnostics are matched by their English text and code.
  DOTNET_CLI_UI_LANGUAGE=en DOTNET_NOLOGO=1 DOTNET_CLI_TELEMETRY_OPTOUT=1 dotnet "${args[@]}" "$@" 9>&-
}
