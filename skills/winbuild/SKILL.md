---
name: winbuild
description: Build Windows x64/x86/arm64 binaries and installers on macOS without a VM. Use when a task needs a Windows .exe, .dll, or setup file from a Flutter, Rust, CMake, .NET (console, WinForms, WPF), Inno Setup, or NSIS project, or when checking whether Windows binaries can start on a clean PC.
---

# winbuild

Run one command and read one JSON object:

```bash
winbuild build <project-dir> --arch x64 --json
```

- If `winbuild` is not on PATH, call it by its full path; commands in `next` are always runnable as printed.
- `ok: true` means the outputs in `artifacts` were built and `verified` for a clean PC (no missing DLLs, right architecture). It does not mean they were run on Windows; say so when you report.
- `artifacts` lists the output folder first. Ship the whole folder, not only the `.exe`: DLLs, Flutter `data/`, and .NET runtime files belong to it.
- On failure, read `error.code`, `diagnostics`, and `error.next`. `next` holds commands to run, best first. If the diagnostics are not enough, `winbuild logs <runId> --json` returns the end of the log.
- Give long builds a generous timeout. A first Flutter build takes minutes; unchanged rebuilds are much faster.

| exitCode | Meaning | Do |
|---|---|---|
| 0 | built and verified | use `artifacts` |
| 2 | wrong option | fix the command |
| 3 | project not found, ambiguous, or unsupported | pick from `next`, or stop and say why |
| 4 | tool missing, or Wine does not run here; not a fault of the project | run the first command in `next`; `winbuild bootstrap` downloads several GB, so ask the user first |
| 5 | project error | fix the code at `diagnostics` |
| 6 | output would not start on a clean PC, or signing failed | fix the reported file |
| 7, 8 | network, or another build is running | retry |
| 9 | a person has to act: accept Microsoft's license terms, or settle GitHub billing | show the user `error.message`; run the command in `next` only if they agree |
| 10 | the sandbox blocks Wine or the winbuild home | run the first command in `next` outside the sandbox |
| 130 | interrupted | run it again |

## Options

- `--arch x64,arm64`: one output folder each, built in order; the first failure stops the rest. Flutter supports x64 and arm64; Rust, CMake, and .NET also x86.
- `--stack rust|cmake|dotnet|flutter|inno|nsis`: choose when one folder holds projects of different kinds. For two of the same kind, pass the project file (`a.csproj`, `b.iss`) instead of the folder.
- `--out DIR`: output folder. By default Flutter writes to its usual `build/windows/<arch>/runner/Release`, and everything else to `~/.winbuild/out/<name>-<id>/<arch>`. Files that winbuild did not create there are kept, except in a Flutter app's `data/flutter_assets`.
- `-- <args>`: passed to the underlying tool, so `--json` and the options above go before it. Flutter: `-- --dart-define KEY=VALUE --build-name 1.2.0`. Inno Setup and NSIS: `-- /DAppVersion=1.2.0`.

## Other commands

- `winbuild detect <dir> --json`: what would be built, without building.
- `winbuild doctor --json`: installed tools and what this sandbox allows.
- `winbuild gen-snapshot <app-dir> --json`: run once per Flutter version, outside the sandbox. It builds the Windows compiler of the Flutter SDK that the app uses, for macOS: a few minutes and a 0.3 GB download, plus the Windows engine that every Flutter build needs (70 MB, 260 MB unpacked per architecture; `--arch x64` leaves out arm64). After that, Flutter builds need no Wine, so a sandbox that blocks Wine does not stop them. The output is the same.
- `winbuild verify <dir> --json`: check binaries built elsewhere. Add `--arch x64` to also require one architecture.
- `winbuild test <folder|setup.exe> --json`: runs a build on real Windows in GitHub Actions. That can cost money, so it is off until the user sets `WINBUILD_TEST_REPO`; do not set it, and do not suggest it unless asked. `lib/windows_test.ps1` is the same check for any Windows machine: `powershell -ExecutionPolicy Bypass -File windows_test.ps1 -Folder <dir> -Start <app.exe or setup.exe> -Out report` writes `report/result.json` and a picture of the screen.
- `winbuild sign <dir|file...> --json`: signs the unsigned programs and DLLs in a folder and lists those that were signed already in `data.kept`. Sign the files before you pack them into an installer, then the installer. The user sets `WINBUILD_SIGN_CERT` and `WINBUILD_SIGN_PASS` for a .pfx, or `WINBUILD_SIGN_COMMAND` for a key in an HSM or cloud service, and `WINBUILD_SIGN_TSA` for the timestamp. Never ask for their values, and pass secrets inside `WINBUILD_SIGN_COMMAND` as variables, not as text. Warnings name what was left unsigned or has no timestamp.
- `winbuild cargo <crate> --arch x64 <cargo args>`: any cargo command for a Windows target.
- `winbuild gc --dry-run --json`: what could be deleted to free disk space, with sizes. Show it to the user before running it without `--dry-run`. Build outputs are never deleted.
- `winbuild explain <CODE>`: what an error or diagnostic code means and how to fix it.
- `winbuild help`: also lists the user's own recipes from `~/.winbuild/recipes`. Prefer a recipe named after the project to building its parts yourself. Its result has `verified: false`.

## Installers and resources

- NSIS (`.nsi`) needs no Wine, Inno Setup (`.iss`) does. Choose NSIS for a new installer: the last macOS that can run Wine is 27.
- An NSIS script must be UTF-8 (`Unicode true`). The setup file gets the name in `OutFile` and lands in `--out`.
- `.rc` files may be UTF-8, UTF-16, or CP949. Add `#pragma code_page(949)` to a CP949 file; without it winbuild warns. Text that cannot be read is an error with file and line.

Builds already share the cores with other winbuild runs and run at low priority. Set `WINBUILD_JOBS=<n>` only when the user asks for more or less load.

Not supported: WinUI 3, MFC, C++/CLI, .NET Framework, MSBuild C++ projects (they need Windows), and for now Go, Tauri, and Electron.
