"""Results of a winbuild command: error codes, log summaries, and the JSON envelope.

  cli_report.py <text|json> finish --command=C --run-dir=D --rc=N --ms=N [--unverified] [-- <argv to repeat>]
  cli_report.py <text|json> emit --command=C [--code=CODE --message=TEXT [--next=CMD]...] [--help-text=TEXT]
  cli_report.py <text|json> detected --command=C --file=<detect.json>
  cli_report.py <text|json> doctor --file=<rows.tsv>
  cli_report.py <text|json> explain --code=CODE
  cli_report.py <text|json> logs --run-dir=D [--tail=N]

Each prints the result and exits with the documented exit code. <run-dir> holds output.log,
steps.tsv (<id> <status> <ms>), artifacts.tsv (<arch> <path>), removed.tsv (<bytes> <path> <reason>), and
kept.tsv (<signer> <path>).
"""

import argparse
import hashlib
import json
import os
import pathlib
import re
import shlex
import sys

MAX_DIAGNOSTICS = 20

# code: (exit code, retryable, meaning, what to do)
CATALOG = {
    "WB_INTERNAL": (1, False, "winbuild itself failed", "Read the log; this is a bug in winbuild."),
    "WB_USAGE": (2, False, "wrong command or option", "Run `winbuild help`."),
    "WB_PROJECT_NOT_FOUND": (3, False, "the path does not exist", "Check the path."),
    "WB_PROJECT_NOT_DETECTED": (3, False, "no project winbuild can build in this folder", "Pass the folder that holds the project file."),
    "WB_PROJECT_AMBIGUOUS": (3, False, "several projects in this folder", "Choose one with --stack or pass the project file."),
    "WB_STACK_UNSUPPORTED": (3, False, "this kind of project cannot be built here", "Build it on Windows, or use the suggested tool."),
    "WB_GEN_SNAPSHOT_UNSUPPORTED": (3, False, "winbuild cannot build this Flutter version's Windows compiler for macOS",
                                    "Keep building with Wine, which winbuild uses by itself; this needs a change in winbuild."),
    "WB_TOOL_MISSING": (4, False, "a required tool is not installed", "Run `winbuild bootstrap`, then `winbuild doctor`."),
    "WB_BUILD_FAILED": (5, False, "compile, link, or script error in the project", "Fix the reported diagnostics."),
    "WB_VERIFY_FAILED": (6, False, "the output would not start on a clean PC", "Fix the reported file; the previous output was kept."),
    "WB_SIGN_FAILED": (6, False, "signing failed", "Read the message; check WINBUILD_SIGN_CERT and WINBUILD_SIGN_PASS, or WINBUILD_SIGN_COMMAND and WINBUILD_SIGN_TSA."),
    "WB_DOWNLOAD_FAILED": (7, True, "a download failed", "Check the network and retry."),
    "WB_RUNNER_TIMEOUT": (7, True, "no Windows runner finished the test in time", "Look at the Actions page of the repository, then retry."),
    "WB_ACCOUNT_BLOCKED": (9, False, "GitHub refuses to run jobs for this account", "Ask the user to check Billing & plans in the GitHub settings."),
    "WB_LOCK_BUSY": (8, True, "another build held the lock too long", "Retry when it has finished."),
    "WB_CONSENT_REQUIRED": (9, False, "a person has to accept license terms first", "Show the user the terms named in the message; run the command in `next` only if they agree."),
    "WB_SANDBOX_BLOCKED": (10, False, "the sandbox blocks Wine or writes to the winbuild home", "Run the same command outside the sandbox."),
    "WB_INTERRUPTED": (130, True, "the build was interrupted", "Run it again; finished work is cached."),
}

# Codes that appear in diagnostics (from lib/pe_gate.py): meaning, what to do.
GATE_CODES = {
    "WB_PE_INVALID": ("the file is truncated or not a Windows binary", "Rebuild it; copy it again if it came from elsewhere."),
    "WB_NO_BINARIES": ("the folder has no .exe or .dll", "Pass the folder that holds the binaries."),
    "WB_PE_ARCH_MISMATCH": ("binaries that are used together have different architectures", "Rebuild the file for the architecture of the program that loads it."),
    "WB_NO_ASLR_OR_DEP": ("a memory protection is switched off", "Remove linker flags such as /DYNAMICBASE:NO and /NXCOMPAT:NO."),
    "WB_VCRT_MISSING": ("needs the Visual C++ runtime, which Windows does not include", "Rebuild it with winbuild (its default CRT mode needs no runtime), or put the named DLL next to the .exe."),
    "WB_DEBUG_CRT": ("uses the debug C runtime, which may not be shipped", "Build the Release configuration."),
    "WB_DLL_MISSING": ("imports a DLL that is neither in the folder nor part of Windows", "Put the named DLL next to the .exe."),
    "WB_FLUTTER_FILE_MISSING": ("a file the Flutter engine loads at start is missing", "Rebuild with winbuild build."),
    "WB_AOT_INVALID": ("data/app.so is missing or for another architecture", "Rebuild with winbuild build."),
    "WB_WINDOWS_RUN": ("the program or its installer did not work on real Windows", "Look at the picture and result.json in artifacts or in the log folder."),
    "WB_NATIVE_ASSETS": ("a DLL that a Dart package loads is missing", "Rebuild with winbuild build."),
}

# Tools `winbuild bootstrap` does not install.
INSTALL = {
    "cmake": "brew install cmake", "ninja": "brew install ninja", "dotnet": "brew install dotnet",
    "Xcode": "open https://apps.apple.com/app/xcode/id497799835",
    "gh": "brew install gh && gh auth login", "makensis": "brew install makensis",
    "flutter": "brew install --cask flutter", "sccache": "brew install sccache",
    # Not the Homebrew formula: it is keg-only, so cargo would still not be on PATH.
    "cargo": "open https://rustup.rs", "rustup": "open https://rustup.rs",
}

# First match wins. Specific causes come before the generic "something failed" messages.
CLASSIFY = [
    ("WB_ACCOUNT_BLOCKED", r"^winbuild: GitHub did not start the test because of the account's billing"),
    ("WB_GEN_SNAPSHOT_UNSUPPORTED", r"^winbuild: .*(dart\.patch does not fit Dart|gen_snapshot built for \S+ does not (fit|write))"),
    ("WB_LOCK_BUSY", r"^winbuild: (timed out waiting for lock|another build is running)"),
    ("WB_RUNNER_TIMEOUT", r"^winbuild: timed out waiting for a Windows runner"),
    ("WB_PROJECT_NOT_FOUND", r"^winbuild: no such file or folder: "),
    ("WB_VERIFY_FAILED", r"^gate: (error|FAILED)|^winbuild: verify failed"),
    ("WB_SIGN_FAILED", r"^winbuild: (failed to sign|signing certificate not found|signed output could not|WINBUILD_SIGN_CERT is not set)"),
    ("WB_TOOL_MISSING", r"^winbuild: .*(not found (at|in PATH|under|on PATH)|no Flutter SDK at|osslsigncode not found|OpenSSL 3 not found|gh is not signed in|no MSVC toolset|no Windows SDK import)"
                        r"|^\S+: line \d+: (cargo|cmake|ninja|rustup|dotnet|python3|flutter): command not found"),
    ("WB_DOWNLOAD_FAILED", r"^winbuild: failed to (download|upload)|^Error: HTTP GET request for .* failed|^error: could not download file from|^curl: \(\d+\)|SocketException: Failed host lookup"
                           r"|^error: failed to download|^(?!warning).*(NU1301|Could not resolve host|network failure seems to have happened)"),
    ("WB_USAGE", r"^usage: |^winbuild: (unknown option|unknown arch|unsupported arch|unsupported Flutter Windows arch|unknown CRT mode)|^winbuild: .* requires a value|^winbuild: \S+ is public, so"),
]

DIAGNOSTICS = [
    # clang-cl / dotnet: file(line,col): error CODE: message
    re.compile(r"^(?P<file>\S.*?)\((?P<line>\d+),(?P<col>\d+)\): (?:fatal )?error ?(?P<code>[A-Z]+\d+)?: (?P<msg>.*?)(?: \[[^\]]+proj\])?$"),
    # clang / dart: file:line:col: error: message
    re.compile(r"^(?P<file>[^\s:][^:]*):(?P<line>\d+):(?P<col>\d+): (?:fatal )?[Ee]rror: (?P<msg>.*)$"),
    # ISCC, whose progress text can precede the message on the same line
    re.compile(r"^(?:\w*?)Error on line (?P<line>\d+) in (?P<file>(?:[A-Z]:)?[^:]+): (?P<msg>.*)$"),
    # lib/rc.py
    re.compile(r"^winbuild: resource script (?P<file>.+?)(?::(?P<line>\d+))?: (?P<msg>.*)$"),
    re.compile(r"^gate: error (?P<code>\w+) (?P<file>.+?): (?P<msg>.*)$"),
    re.compile(r"^(?:lld-link|clang-cl|clang|llvm-rc|llvm-mt|ninja): (?:fatal )?error: (?P<msg>.*)$"),
    re.compile(r"^(?:MSBUILD : )?error (?P<code>[A-Z]+\d+): (?P<msg>.*?)(?: \[[^\]]+proj\])?$"),
]
RUST_ERROR = re.compile(r"^error(?:\[(?P<code>E\d+)\])?: (?P<msg>.*)$")
RUST_LABEL = re.compile(r"^\s*\|[\s|-]*\^+ (?P<label>.+)$")
RUST_PLACE = re.compile(r"^\s+--> (?P<file>.+?):(?P<line>\d+):(?P<col>\d+)")
CMAKE_ERROR = re.compile(r"^CMake Error at (?P<file>.+?):(?P<line>\d+)")
NSIS_ERROR = re.compile(r'^Error in script "(?P<file>.+)" on line (?P<line>\d+) -- aborting')
NSIS_INCLUDE = re.compile(r'^!include: error in script: "(?P<file>.+)" on line (?P<line>\d+)')
NSIS_PLAIN = re.compile(r"^Error: (?P<msg>.+)$")  # errors that have no line number
NSIS_WARNING = re.compile(r"^warning(?:: (?=!warning)| (?=\d{4}:))")
ANSI = re.compile(r"\x1b\[[0-9;]*m")


def log_lines(run_dir):
    try:
        text = (run_dir / "output.log").read_text(encoding="utf-8", errors="replace")
    except OSError:
        return []
    return [ANSI.sub("", line).rstrip("\r") for line in text.splitlines()]


def nsis_error(lines, i):
    """makensis says why before it says where. Returns (reason, place) for the location at <i>."""
    script = NSIS_ERROR.match(lines[i]).group("file")
    place = NSIS_ERROR.match(lines[i]).groupdict()
    j = i - 1
    while j > 0 and (NSIS_INCLUDE.match(lines[j]) or lines[j].startswith("Error in macro ") or not lines[j].strip()):
        included = NSIS_INCLUDE.match(lines[j])
        if included:  # the last one met going back is the innermost file
            place = dict(included.groupdict(), file=os.path.join(os.path.dirname(script), included.group("file")))
        j -= 1
    # A wrong command is followed by its usage text, which may take several lines.
    usage = next((n for n in range(j, max(j - 6, 0), -1) if lines[n].startswith("Usage: ")), None)
    return lines[usage - 1 if usage else j], place


def diagnostics(lines):
    found, seen = [], set()

    def add(m, message=None, place=None):
        groups = m.groupdict()
        item = {"message": (message or groups.get("msg") or "").strip()}
        groups.update(place or {})
        if groups.get("file"):
            path = groups["file"].strip()
            item["file"] = path[2:].replace("\\", "/") if path.startswith("Z:\\") else path  # Wine maps / to Z:
        for source, name in (("line", "line"), ("col", "column")):
            if groups.get(source):
                item[name] = int(groups[source])
        if groups.get("code"):
            item["code"] = groups["code"]
        key = json.dumps(item, sort_keys=True)
        if item["message"] and key not in seen:
            seen.add(key)
            found.append(item)

    for i, line in enumerate(lines):
        m = RUST_ERROR.match(line)
        if m:
            place = next((RUST_PLACE.match(n).groupdict() for n in lines[i + 1:i + 4] if RUST_PLACE.match(n)), None)
            # "aborting due to ..." and "could not compile ..." only repeat what came before.
            if place or not re.match(r"(aborting due|could not compile)", m.group("msg")):
                # "mismatched types" alone says little; the label under the code says which ones.
                block = lines[i + 1:next((n for n in range(i + 1, len(lines)) if not lines[n].strip()), len(lines))]
                label = next((RUST_LABEL.match(n).group("label") for n in block if RUST_LABEL.match(n)), None)
                add(m, message=f"{m.group('msg')}: {label}" if label else None, place=place)
            continue
        m = NSIS_ERROR.match(line)
        if m:
            reason, place = nsis_error(lines, i)
            add(m, message=reason, place=place)
            continue
        m = NSIS_PLAIN.match(line)
        # Next to a located error, this line is that error's reason and is reported there.
        if m and "winbuild: makensis failed" in lines and not any(NSIS_ERROR.match(n) for n in lines):
            add(m)
            continue
        m = CMAKE_ERROR.match(line)
        if m:
            add(m, message=" ".join(n.strip() for n in lines[i + 1:i + 4] if n.strip()))
            continue
        for pattern in DIAGNOSTICS:
            m = pattern.match(line)
            if m:
                add(m)
                break
    if not found:
        # Not progress ("...") and not warnings: a warning is no cause, and the result lists it as one.
        found = [{"message": re.sub("^winbuild: ", "", line)} for line in dict.fromkeys(lines)
                 if line.startswith(("winbuild: ", "usage: "))
                 and not line.startswith("winbuild: warning: ") and not line.endswith("...")][-5:]
    return found


def log_warnings(lines):
    found = [line.split("warning: ", 1)[1] for line in lines if line.startswith("winbuild: warning: ")]
    found += [line[len("gate: warning "):] for line in lines if line.startswith("gate: warning ")]
    found += [NSIS_WARNING.sub("", line) for line in lines if NSIS_WARNING.match(line)]
    return list(dict.fromkeys(found))[:MAX_DIAGNOSTICS]


def classify(lines, rc):
    if rc in (130, 143):
        return "WB_INTERRUPTED"
    for code, pattern in CLASSIFY:
        regex = re.compile(pattern)
        if any(regex.search(line) for line in lines):
            return code
    return "WB_BUILD_FAILED"


def error(code, message=None, next_steps=()):
    _, retryable, meaning, _ = CATALOG[code]
    # WB_SELF is a path when `winbuild` is not on the caller's PATH, so the steps run as printed.
    me = os.environ.get("WB_SELF", "winbuild")
    steps = [me + step[len("winbuild"):] if step.startswith("winbuild ") else step for step in next_steps]
    return {"code": code, "message": message or meaning, "retryable": retryable, "next": steps}


def envelope(command, err=None, **fields):
    exit_code = CATALOG[err["code"]][0] if err else 0
    status = "succeeded" if not err else "interrupted" if err["code"] == "WB_INTERRUPTED" else "failed"
    result = {
        "schema": "winbuild.result", "schemaVersion": 1, "command": command, "ok": not err, "status": status,
        "exitCode": exit_code, "verified": False, "error": err, "diagnostics": [], "diagnosticsTruncated": 0,
        "warnings": [], "artifacts": [], "steps": [], "runId": None, "logDir": None, "durationMs": None, "data": None,
    }
    result.update(fields)
    return result


def show(result, mode):
    if mode == "json":
        print(json.dumps(result, ensure_ascii=False))
        return result["exitCode"]
    err = result["error"]
    if err:
        print(f"winbuild {result['command']}: {err['code']}: {err['message']}")
        for d in result["diagnostics"]:
            place = ":".join(str(d[k]) for k in ("file", "line", "column") if k in d)
            print("  " + (place + ": " if place else "") + (d["code"] + ": " if "code" in d else "") + d["message"])
        if result["diagnosticsTruncated"]:
            print(f"  ... {result['diagnosticsTruncated']} more in the log")
        for step in err["next"]:
            print(f"next: {step}")
    else:
        print(f"winbuild {result['command']}: ok" + (" (verified)" if result["verified"] else ""))
    for warning in result["warnings"]:
        print(f"warning: {warning}")
    for a in result["artifacts"]:
        print(f"output: {a['path']}" + (f" ({a['arch']})" if a.get("arch") else ""))
    if result["command"] == "gc" and result["ok"]:
        for item in result["data"]["removed"]:
            print(f"{'would remove' if result['data']['dryRun'] else 'removed'}: {item['bytes'] >> 20} MB {item['path']} ({item['reason']})")
        print(f"total: {result['data']['bytes'] >> 20} MB")
    if result["command"] == "sign" and result["data"]:
        for item in result["data"]["kept"]:
            print(f"kept: {item['path']} (signed by {item['signer']})")
    if result["logDir"]:
        print(f"log: {result['logDir']}/output.log")
    return result["exitCode"]


def tsv(path):
    try:
        return [line.split("\t") for line in path.read_text(encoding="utf-8").splitlines() if line]
    except OSError:
        return []


def artifact(arch, path):
    p = pathlib.Path(path)
    item = {"path": path, "kind": "folder" if p.is_dir() else p.suffix.lstrip(".").lower() or "file"}
    if arch and arch != "-":
        item["arch"] = arch
    if p.is_file():
        digest = hashlib.sha256()
        with p.open("rb") as f:
            for block in iter(lambda: f.read(1 << 20), b""):
                digest.update(block)
        item.update(bytes=p.stat().st_size, sha256=digest.hexdigest())
    return item


def finish(args):
    run_dir = pathlib.Path(args.run_dir)
    lines = log_lines(run_dir)
    fields = {
        "runId": run_dir.name, "logDir": str(run_dir), "durationMs": args.ms,
        "steps": [{"id": s[0], "status": s[1], "ms": int(s[2])} for s in tsv(run_dir / "steps.tsv")],
    }
    removed = [{"path": path, "bytes": int(size), "reason": reason} for size, path, reason in tsv(run_dir / "removed.tsv")]
    if args.command == "gc":
        # "removed" is what would go when the caller asked for --dry-run.
        fields["data"] = {"dryRun": "--dry-run" in args.rerun, "bytes": sum(r["bytes"] for r in removed), "removed": removed}
    if args.command == "sign":
        fields["data"] = {"kept": [{"path": path, "signer": signer} for signer, path in tsv(run_dir / "kept.tsv")]}
    if args.command == "test":
        try:
            fields["data"] = json.loads((run_dir / "windows/result.json").read_text(encoding="utf-8"))
        except (OSError, ValueError):
            pass  # it did not get as far as running
    fields["warnings"] = log_warnings(lines)
    if args.rc == 0 or args.command == "test": # the picture matters most when the test failed
        fields["artifacts"] = [artifact(arch, path) for arch, path in tsv(run_dir / "artifacts.tsv")]
    if args.rc == 0:
        return show(envelope(args.command, verified=not args.unverified, **fields), args.mode)

    code = classify(lines, args.rc)
    found = diagnostics(lines) if code != "WB_INTERRUPTED" else []
    named = [INSTALL[t] for t in INSTALL if any(re.search(rf"\b{t}(: command)? not found", line) for line in lines)]
    if any(line.startswith("winbuild: no Flutter SDK at") for line in lines):
        named.append(INSTALL["flutter"])
    if any(line.startswith("winbuild: gh is not signed in") for line in lines):
        named.append("gh auth login")
    steps = [f"winbuild logs {run_dir.name}"]
    if code == "WB_USAGE":
        steps = ["winbuild help"]
    elif code == "WB_TOOL_MISSING" and (named or args.command != "bootstrap"): # bootstrap cannot repair itself
        steps = named or ["winbuild bootstrap --json"]
    if CATALOG[code][1] and args.rerun:
        steps = [" ".join(map(shlex.quote, args.rerun))]
    if code == "WB_VERIFY_FAILED" and found and found[0].get("code") in GATE_CODES:
        steps = [f"winbuild explain {found[0]['code']}"]
    return show(envelope(args.command, error(code, None, steps), diagnostics=found[:MAX_DIAGNOSTICS],
                         diagnosticsTruncated=max(0, len(found) - MAX_DIAGNOSTICS), **fields), args.mode)


def emit(args):
    err = error(args.code, args.message, args.next or []) if args.code else None
    return show(envelope(args.command, err, data={"help": args.help_text} if args.help_text else None), args.mode)


def detected(args):
    data = json.loads(pathlib.Path(args.file).read_text(encoding="utf-8"))
    problem = data.pop("error", None)
    err = error(problem["code"], problem["message"], problem["next"]) if problem else None
    result = envelope(args.command, err, data=data)
    code = show(result, args.mode)
    if args.mode == "text":
        for c in data["candidates"]:
            print(f"{'supported' if c['supported'] else 'unsupported'}: {c['stack']} {c['project']}"
                  + (f" ({c['reason']})" if "reason" in c else ""))
    return code


def explain(args):
    if args.code in GATE_CODES:
        meaning, action = GATE_CODES[args.code]
        code = show(envelope("explain", data={"code": args.code, "meaning": meaning, "action": action}), args.mode)
        if args.mode == "text":
            print(f"{args.code} (reported by verification): {meaning}. {action}")
        return code
    if args.code not in CATALOG:
        return show(envelope("explain", error("WB_USAGE", f"unknown error code {args.code}; known: {', '.join([*CATALOG, *GATE_CODES])}")), args.mode)
    exit_code, retryable, meaning, action = CATALOG[args.code]
    data = {"code": args.code, "exitCode": exit_code, "retryable": retryable, "meaning": meaning, "action": action}
    code = show(envelope("explain", data=data), args.mode)
    if args.mode == "text":
        print(f"{args.code} (exit {exit_code}{', retryable' if retryable else ''}): {meaning}. {action}")
    return code


def logs(args):
    run_dir = pathlib.Path(args.run_dir)
    lines = log_lines(run_dir)
    found = diagnostics(lines)
    tail = lines[-args.tail:] if args.tail else []
    code = show(envelope("logs", runId=run_dir.name, logDir=str(run_dir), diagnostics=found[:MAX_DIAGNOSTICS],
                         diagnosticsTruncated=max(0, len(found) - MAX_DIAGNOSTICS), warnings=log_warnings(lines), data={"tail": tail}), args.mode)
    if args.mode == "text":
        print("\n".join(tail))
    return code


def doctor(args):
    rows = [dict(zip(("name", "status", "detail", "path"), row)) for row in tsv(pathlib.Path(args.file))]
    missing = [r["name"] for r in rows if r["status"] == "MISSING"]
    err = None
    if missing or not rows:
        steps = [INSTALL[m] for m in missing if m in INSTALL]
        if set(missing) - set(INSTALL):
            steps.append("winbuild bootstrap --json")
        err = error("WB_TOOL_MISSING", "missing: " + ", ".join(missing), steps)
    # Not an error: projects that need no Wine still build.
    blocked = [f"{r['name']}: {r['detail']}" for r in rows if r["status"] == "BLOCKED"]
    return show(envelope("doctor", err, warnings=blocked, data={"components": rows}), "json")


def main():
    # Escapes bytes that are not valid UTF-8 in file names; the result is still JSON.
    sys.stdout.reconfigure(encoding="utf-8", errors="backslashreplace")
    argv = sys.argv[1:]
    rerun = argv[argv.index("--") + 1:] if "--" in argv else []
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("mode", choices=("text", "json"))
    parser.add_argument("action", choices=("finish", "emit", "detected", "doctor", "explain", "logs"))
    for name in ("--command", "--code", "--message", "--help-text", "--file", "--run-dir"):
        parser.add_argument(name)
    parser.add_argument("--next", action="append")
    parser.add_argument("--rc", type=int)
    parser.add_argument("--ms", type=int)
    parser.add_argument("--tail", type=int, default=40)
    parser.add_argument("--unverified", action="store_true")
    args = parser.parse_args(argv[:argv.index("--")] if "--" in argv else argv)
    args.rerun = rerun
    return globals()[args.action](args)


if __name__ == "__main__":
    sys.exit(main())
