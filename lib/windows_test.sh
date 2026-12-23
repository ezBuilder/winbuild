# winbuild test: run a finished build on a real Windows machine. Source this after lib/env.sh.
#
#   wb_windows_test <folder|program.exe|setup.exe> [--arch x64|arm64] [--run app.exe] [--seconds N]
#
# Everything winbuild checks on the Mac is a prediction. This starts the program on a GitHub
# Windows runner, or installs, starts, and uninstalls it, and brings back what happened and a
# picture of the screen (.github/workflows/windows-test.yml, lib/windows_test.ps1).
#
# Only for users who chose to: WINBUILD_TEST_REPO names a repository of theirs that may run GitHub
# Actions, which can cost money. The build is uploaded to a draft release of it and deleted
# afterwards. It must be private, since run reports of a public one can be read by anyone.
# WINBUILD_TEST_REF selects the branch whose workflow is used (default: the default branch).

wb_windows_test() {
  local path="" arch="" run="" seconds=15 built_for start
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --arch|--run|--seconds)
        [ -n "${2:-}" ] || { echo "winbuild: $1 requires a value" >&2; return 2; }
        case "$1" in
          --arch) arch="$2" ;;
          --run) run="$2" ;;
          --seconds) seconds="$2" ;;
        esac
        shift 2
        ;;
      --arch=*|--run=*|--seconds=*) set -- "${1%%=*}" "${1#*=}" "${@:2}" ;;
      -*) echo "winbuild: unknown option '$1' for test" >&2; return 2 ;;
      *)
        [ -z "$path" ] || { echo "usage: winbuild test <folder|program.exe|setup.exe> [options]" >&2; return 2; }
        path="$1"
        shift
        ;;
    esac
  done
  case "$seconds" in *[!0-9]*) echo "usage: winbuild test --seconds <whole number>" >&2; return 2 ;; esac
  [ "$seconds" -ge 1 ] && [ "$seconds" -le 300 ] || { echo "usage: winbuild test --seconds <1 to 300>" >&2; return 2; }
  # Everything about the build is settled before anything leaves this Mac.
  [ -n "$path" ] || { echo "usage: winbuild test <folder|program.exe|setup.exe> [options]" >&2; return 2; }
  [ -e "$path" ] || { echo "winbuild: no such file or folder: $path" >&2; return 1; }
  built_for="$(_wb_wt_inspect "$path" "$run")" || return 1
  IFS=$'\t' read -r built_for start <<< "$built_for"
  arch="${arch:-$built_for}"
  # In a folder --run has named the file to start; for an installer it is what to start afterwards.
  [ ! -d "$path" ] || run=""
  if [ -z "${WINBUILD_TEST_REPO:-}" ]; then
    echo "usage: winbuild test runs on GitHub Actions, which can cost money, so it is off until the user sets WINBUILD_TEST_REPO=<owner/private-repository>; do not set it for them" >&2
    return 2
  fi
  command -v gh >/dev/null 2>&1 || { echo "winbuild: gh not found in PATH" >&2; return 1; }
  case "$arch" in
    x64|arm64) ;;
    x86) arch=x64 ;;
    *) echo "winbuild: unsupported arch '$arch' for test (expected x64 or arm64)" >&2; return 2 ;;
  esac
  _wb_wt_run "$path" "$arch" "$start" "$run" "$seconds"
}

# Check that <path> is a finished build, choose the file to start, and print "<x64 or arm64>\t<file>"
# for it. ARM64 Windows runs x64 and x86 programs too, but not the other way round.
_wb_wt_inspect() {
  python3 - "$1" "$2" <<'PY'
import pathlib, re, struct, sys
path, run = pathlib.Path(sys.argv[1]), sys.argv[2].replace("\\", "/")

def machine(file):
    data = file.open("rb").read(4096)
    if data[:2] == b"MZ" and len(data) > 64:
        at = struct.unpack_from("<I", data, 60)[0]
        if data[at:at + 4] == b"PE\0\0":
            return {0x8664: "x64", 0x14C: "x86", 0xAA64: "arm64"}.get(struct.unpack_from("<H", data, at + 4)[0], "?")

if path.is_file():
    chosen, name = path, path.name
else:
    # The whole folder is uploaded, so it must not be a project with its sources and secrets.
    private = sorted(p.name for p in path.iterdir() if p.name == ".git" or p.name.startswith(".env"))
    if private:
        sys.exit(f"usage: winbuild test <folder with the finished build>: {path} looks like a project folder (it has {', '.join(private)})")
    every = {p.relative_to(path).as_posix(): p for p in path.rglob("*") if p.suffix.lower() == ".exe" and machine(p)}
    if run:
        names = [n for n in every if n.lower() == run.lower()] or [n for n in every if n.lower().endswith("/" + run.lower())]
        problem = f"there is no {run} in {path}"
    else:
        # Not an uninstaller, and not the crash helper that comes with every .NET program.
        names = [n for n in every if not re.match(r"unins|createdump\.exe$", n.rsplit("/", 1)[-1], re.I)]
        names = [n for n in names if "/" not in n] or names
        problem = "none found"
        if not names:
            sys.exit(f"gate: error WB_NO_BINARIES {path}: no Windows program to run")
    if len(names) != 1:
        sys.exit(f"usage: winbuild test --run <program>: choose the one to start: {', '.join(sorted(names)) or problem}")
    name, chosen = names[0], every[names[0]]
built_for = machine(chosen)
if not built_for:
    sys.exit(f"gate: error WB_NO_BINARIES {path}: no Windows program to run")
print("arm64" if built_for == "arm64" else "x64", name, sep="\t")
PY
}

_wb_wt_run() (
  path="$1" arch="$2" start="$3" run="$4" seconds="$5" id="" released=0
  # In text mode an interrupt also ends the reader of this output; the cleanup must survive that.
  trap '' PIPE
  repo="$WINBUILD_TEST_REPO"
  gh auth token >/dev/null 2>&1 || { echo "winbuild: gh is not signed in to GitHub (run: gh auth login)" >&2; exit 1; }
  info="$(gh repo view "$repo" --json nameWithOwner,isPrivate,defaultBranchRef,viewerPermission \
    --jq '[.nameWithOwner, .isPrivate, .defaultBranchRef.name, .viewerPermission] | @tsv' 2>&1)" \
    || { echo "winbuild: failed to download the settings of the repository '$repo' (WINBUILD_TEST_REPO chooses another): $info" >&2; exit 1; }
  IFS=$'\t' read -r repo private branch permission <<< "$info"
  if [ "$private" != true ]; then
    echo "winbuild: $repo is public, so anyone could read the report; set WINBUILD_TEST_REPO to a private repository with .github/workflows/windows-test.yml" >&2
    exit 1
  fi

  case "$permission" in
    ADMIN|MAINTAIN|WRITE) ;;
    *) echo "usage: winbuild test needs a repository you may write to, and $repo is not (permission: ${permission:-none})" >&2; exit 2 ;;
  esac
  workflow="$(gh api "repos/$repo/actions/workflows/windows-test.yml" --jq .state 2>&1)" || workflow="missing"
  if [ "$workflow" != active ]; then
    echo "usage: winbuild test needs .github/workflows/windows-test.yml on the default branch of $repo, enabled (it is: $workflow)" >&2
    exit 2
  fi

  tag="windows-test-$(date +%Y%m%d-%H%M%S)-$$"
  stage="$(mktemp -d "${TMPDIR:-/tmp}/wb-windows-test.XXXXXX")" || exit 1
  cleanup() {
    rm -rf "${stage:?}"
    [ -z "$id" ] || gh run cancel "$id" -R "$repo" >/dev/null 2>&1
    [ "$released" -eq 0 ] || gh release delete "$tag" -R "$repo" --yes >/dev/null 2>&1 \
      || echo "winbuild: warning: could not delete the draft release $tag in $repo" >&2
  }
  trap cleanup EXIT
  trap 'exit 143' INT TERM HUP

  python3 - "$path" "$stage/app.zip" <<'PY' || { echo "winbuild: cannot pack $path for the upload" >&2; exit 1; }
import pathlib, sys, zipfile
path = pathlib.Path(sys.argv[1])
files = [path] if path.is_file() else sorted(p for p in path.rglob("*") if p.is_file() and p.name != ".DS_Store")
with zipfile.ZipFile(sys.argv[2], "w", zipfile.ZIP_DEFLATED, compresslevel=1, strict_timestamps=False) as z:
    for file in files:
        z.write(file, file.name if path.is_file() else file.relative_to(path))
PY
  if [ "$(stat -f %z "$stage/app.zip")" -ge 2147483648 ]; then
    echo "usage: winbuild test takes up to 2 GB compressed, the limit of GitHub releases; $path is larger" >&2
    exit 2
  fi
  echo "winbuild: uploading $(($(stat -f %z "$stage/app.zip") / 1048576)) MB to a draft release of $repo..." >&2
  released=1 # also when the upload stops halfway
  gh release create "$tag" "$stage/app.zip" -R "$repo" --draft --title "$tag" --notes "winbuild test; deleted when it ends" >/dev/null 2> "$stage/gh.log" \
    || { echo "winbuild: failed to upload the build to $repo: $(tail -n 1 "$stage/gh.log")" >&2; exit 1; }
  gh workflow run windows-test.yml -R "$repo" --ref "${WINBUILD_TEST_REF:-$branch}" \
    -f "tag=$tag" -f "arch=$arch" -f "start=$start" -f "run=$run" -f "seconds=$seconds" >/dev/null 2> "$stage/gh.log" \
    || { echo "winbuild: failed to upload the test request to $repo: $(tail -n 1 "$stage/gh.log")" >&2; exit 1; }

  echo "winbuild: waiting for Windows ($arch)..." >&2
  deadline=$(($(date +%s) + 1800)) status=""
  while [ "$status" != completed ]; do
    if [ "$(date +%s)" -gt "$deadline" ]; then
      echo "winbuild: timed out waiting for a Windows runner; see https://github.com/$repo/actions" >&2
      exit 1
    fi
    sleep 5
    if [ -z "$id" ]; then
      id="$(gh run list -R "$repo" --workflow windows-test.yml -L 20 --json databaseId,displayTitle \
        --jq ".[] | select(.displayTitle == \"windows-test $tag\") | .databaseId" 2>/dev/null)" || id=""
      [ -z "$id" ] || echo "winbuild: https://github.com/$repo/actions/runs/$id" >&2
    else
      # A failed query is asked again until the deadline.
      status="$(gh run view "$id" -R "$repo" --json status --jq .status 2>/dev/null)" || status=""
    fi
  done
  done_id="$id" id=""

  report="${WB_RUN_DIR:-$stage}/windows"
  if ! gh run download "$done_id" -R "$repo" -n report -D "$report" || [ ! -s "$report/result.json" ]; then
    # GitHub says why it did not start a job only in the annotations of that job.
    reason="$(gh api "repos/$repo/actions/runs/$done_id/jobs" --jq '.jobs[].check_run_url' 2>/dev/null | while IFS= read -r url; do
      gh api "$url/annotations" --jq '.[] | select(.annotation_level == "failure") | .message' 2>/dev/null
    done | head -n 1)"
    case "$reason" in
      *"account payments"*|*"spending limit"*) echo "winbuild: GitHub did not start the test because of the account's billing: $reason" >&2 ;;
      *) echo "winbuild: failed to download the report; the runner itself failed${reason:+ ($reason)}: https://github.com/$repo/actions/runs/$done_id" >&2 ;;
    esac
    exit 1
  fi
  for f in screen.png result.json; do
    [ ! -f "$report/$f" ] || wb_record_artifact "$arch" "$report/$f"
  done
  python3 - "$report/result.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1], encoding="utf-8"))
for w in r["warnings"]:
    print(f"gate: warning {w}")
for p in r["problems"]:
    print(f"gate: error WB_WINDOWS_RUN {p['file']}: {p['message']}")
program, installer = r["program"] or {}, r["installer"]
if r["problems"]:
    sys.exit(1)
how = f"kept running for {program['seconds']} s" if program["running"] else "ended with exit code 0"
window = f", window \"{program['window']}\"" if program["window"] is not None else ""
setup = f"installed {installer['name']}, uninstalled it, and it " if installer else ""
print(f"gate: passed on {r['windows']} ({r['machine']}): {setup}{how}{window}")
PY
)
