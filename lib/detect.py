"""Decide how to build a project from the files in it.

Usage: detect.py <path> <stack or ""> <n> [n options] [tool args...]

Prints one JSON object:
  {"stack": ..., "root": ..., "project": ..., "arches": [...], "candidates": [...]}   exit 0
  {"error": {"code": ..., "message": ..., "next": [...]}, "candidates": [...]}         exit 1
A path may be a folder, or one project file (.csproj, .iss, ...). Nothing is guessed: two
possible stacks are an error that lists the choices. The caller's own options and tool
arguments are repeated in the suggested commands.
"""

import json
import os
import pathlib
import re
import shlex
import sys

ARCHES = {
    "flutter": ["x64", "arm64"],
    "rust": ["x64", "x86", "arm64"],
    "cmake": ["x64", "x86", "arm64"],
    "dotnet": ["x64", "x86", "arm64"],
    "inno": [],
    "nsis": [],
}
SKIP_DIRS = {"node_modules", "build", "target", "bin", "obj", "dist", "out", "Pods", "vendor", "third_party"}
DOTNET_PROJECTS = (".csproj", ".fsproj", ".vbproj")
FRAMEWORKS = ("flutter", "tauri", "electron")


def read(path):
    try:
        return path.read_text(encoding="utf-8-sig", errors="replace")
    except OSError:
        return ""


def candidate(stack, project, evidence, reason=None, fix=None):
    item = {"stack": stack, "project": str(project), "evidence": evidence, "supported": reason is None}
    if reason:
        item["reason"] = reason
    if fix:
        item["fix"] = fix
    return item


def dotnet(project):
    text = re.sub(r"<!--.*?-->", "", read(project), flags=re.S)
    if re.search(r"<UseWinUI>\s*true", text, re.I):
        return candidate("dotnet", project, project.name, "WinUI 3 needs the Windows-only XAML compiler; build it on Windows")
    targets = ";".join(re.findall(r"<TargetFramework(?:Version|s)?>([^<]*)<", text, re.I)).split(";")
    targets = [t.strip() for t in targets if t.strip()]
    if targets and all(re.match(r"v?[1-4]\.|net\d{2,3}$", t, re.I) for t in targets):
        return candidate("dotnet", project, project.name, ".NET Framework projects need MSBuild on Windows")
    if re.search(r"Microsoft\.NET\.Sdk\.Maui|<UseMaui>\s*true", text, re.I):
        return candidate("dotnet", project, project.name, "MAUI for Windows builds on WinUI 3, which needs Windows")
    return candidate("dotnet", project, project.name)


def cmake(project):
    text = re.sub(r"#.*", "", read(project))
    if re.search(r"CMAKE_MFC_FLAG", text):
        return candidate("cmake", project, project.name, "MFC is not in the cross sysroot")
    if re.search(r"COMMON_LANGUAGE_RUNTIME", text):
        return candidate("cmake", project, project.name, "C++/CLI is not supported by clang-cl")
    return candidate("cmake", project, project.name)


def package_json(project):
    try:
        data = json.loads(read(project))
    except ValueError:
        return None
    deps = {}
    for key in ("dependencies", "devDependencies"):
        value = data.get(key)
        if isinstance(value, dict):
            deps.update(value)
    if any(name in deps for name in ("electron", "electron-builder", "@electron/packager", "@electron-forge/cli")):
        return candidate("electron", project, "electron in package.json", "Electron is not supported by winbuild yet",
                         "(cd %s && npx electron-builder --win nsis --x64)" % shlex.quote(str(project.parent)))
    return None


def flutter(root):
    if not (root / "lib/main.dart").is_file():
        example = root / "example"
        has_example = (example / "pubspec.yaml").is_file()
        return candidate("flutter", root, "pubspec.yaml", "this is a Flutter package, not an app (no lib/main.dart)",
                         build_command(example, ([], [])) if has_example else None)
    if (root / "windows/CMakeLists.txt").is_file():
        return candidate("flutter", root, "pubspec.yaml, windows/CMakeLists.txt")
    return candidate("flutter", root, "pubspec.yaml", "the app has no windows/ folder",
                     "(cd %s && flutter create --platforms=windows .)" % shlex.quote(str(root)))


def scan(root, everything=False):
    """Candidates in exactly this folder. A framework owns the native projects next to it,
    unless the caller named one of them (<everything>)."""
    try:
        names = {p.name: p for p in root.iterdir()}
    except OSError:
        return []
    found = []

    if re.search(r"^\s+sdk:\s*flutter\b", read(names["pubspec.yaml"]) if "pubspec.yaml" in names else "", re.M):
        found.append(flutter(root))
    for conf in ("src-tauri/tauri.conf.json", "src-tauri/Tauri.toml", "tauri.conf.json"):
        if (root / conf).is_file():
            found.append(candidate("tauri", root / conf, conf, "Tauri is not supported by winbuild yet"))
            break
    electron = package_json(names["package.json"]) if "package.json" in names else None
    if electron:
        found.append(electron)
    if found and not everything:
        return found[:1]

    if "Cargo.toml" in names:
        found.append(candidate("rust", names["Cargo.toml"], "Cargo.toml"))
    if "CMakeLists.txt" in names:
        found.append(cmake(names["CMakeLists.txt"]))
    if "go.mod" in names:
        found.append(candidate("go", names["go.mod"], "go.mod", "Go is not supported by winbuild yet",
                               "(cd %s && GOOS=windows GOARCH=amd64 go build -o app.exe .)" % shlex.quote(str(root))))
    for name in sorted(names):
        suffix = names[name].suffix.lower()
        if suffix in DOTNET_PROJECTS:
            found.append(dotnet(names[name]))
        elif suffix == ".iss":
            found.append(candidate("inno", names[name], name))
        elif suffix == ".nsi":  # .nsh files are only included by one
            found.append(candidate("nsis", names[name], name))
        elif suffix == ".vcxproj":
            found.append(candidate("msbuild", names[name], name, "Visual Studio C++ projects need MSBuild on Windows"))
    return found


def nested(root, depth=3):
    """Folders below <root> that hold a project, for the hint when <root> itself has none."""
    hits, level = [], [root]
    for _ in range(depth):
        below = []
        for folder in level:
            try:
                children = sorted(p for p in folder.iterdir() if p.is_dir() and not p.is_symlink())
            except OSError:
                continue
            for child in children:
                if child.name.startswith(".") or child.name in SKIP_DIRS:
                    continue
                here = scan(child)
                hits += [c for c in here if c["supported"]]
                # Below a framework app are only its own native runners.
                if not any(c["supported"] or c["stack"] in FRAMEWORKS for c in here):
                    below.append(child)
        level = below
    return hits[:10]


def folder(item):
    project = pathlib.Path(item["project"])
    return project if project.is_dir() else project.parent


def fail(code, message, next_steps, candidates):
    print(json.dumps({"error": {"code": code, "message": message, "next": next_steps}, "candidates": candidates},
                     ensure_ascii=False))
    return 1


def build_command(path, options, stack=None):
    before, after = options
    words = ["winbuild", "build", str(path)] + (["--stack", stack] if stack else []) + before + ["--json"]
    return " ".join(map(shlex.quote, words + (["--"] + after if after else [])))


def main():
    # Escapes bytes that are not valid UTF-8 in file names; the result is still JSON.
    sys.stdout.reconfigure(encoding="utf-8", errors="backslashreplace")
    stack, count = sys.argv[2], int(sys.argv[3])
    options = (sys.argv[4:4 + count], sys.argv[4 + count:])
    path = pathlib.Path(os.path.abspath(sys.argv[1]))
    if not path.exists():
        return fail("WB_PROJECT_NOT_FOUND", f"no such path: {path}", [], [])

    found = scan(path if path.is_dir() else path.parent, everything=bool(stack) or path.is_file())
    if path.is_file():
        found = [c for c in found if c["project"] == str(path)]
    if stack:
        chosen = [c for c in found if c["stack"] == stack]
        if not chosen:
            below = [c for c in nested(path) if c["stack"] == stack] if path.is_dir() else []
            return fail("WB_PROJECT_NOT_DETECTED", f"no {stack} project in {path}" + ("; found some in subfolders" if below else ""),
                        [build_command(folder(c), options) for c in below], found or below)
    else:
        chosen = found

    if not chosen:
        below = nested(path) if path.is_dir() else []
        message = f"no supported project in {path}"
        if below:
            message += "; found some in subfolders"
        return fail("WB_PROJECT_NOT_DETECTED", message,
                    list(dict.fromkeys(build_command(folder(c), options) for c in below)), below)
    if len(chosen) > 1:
        stacks = [c["stack"] for c in chosen]
        choices = [build_command(path, options, c["stack"]) if stacks.count(c["stack"]) == 1 else build_command(c["project"], options)
                   for c in chosen if c["supported"]]
        return fail("WB_PROJECT_AMBIGUOUS", f"{len(chosen)} possible projects in {path}: "
                    + ", ".join(pathlib.Path(c["project"]).name for c in chosen), choices, found)
    only = chosen[0]
    if not only["supported"]:
        return fail("WB_STACK_UNSUPPORTED", f"{only['stack']}: {only['reason']}", [only["fix"]] if "fix" in only else [], found)

    project = pathlib.Path(only["project"])
    print(json.dumps({
        "stack": only["stack"],
        "root": str(folder(only)),
        "project": str(project),
        "arches": ARCHES[only["stack"]],
        "candidates": found,
    }, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
