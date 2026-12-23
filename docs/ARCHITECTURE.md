# Architecture

winbuild builds x64, x86, and arm64 Windows programs, DLLs, and installers on an Apple silicon Mac without starting a virtual machine. People and coding agents use the same command, `winbuild build <folder>`, and can act on the result without reading the log.

## Tools

| Part | Tool | Why |
|---|---|---|
| C and C++ | LLVM `clang-cl`, `lld-link`, `llvm-lib`, `llvm-mt` | MSVC ABI, runs natively on macOS |
| C++ runtime and Windows SDK | `xwin` into `$WINBUILD_HOME/winsysroot`, with the UCRT pinned in `toolchain/ucrt.lock` | The UCRT that xwin downloads is outdated |
| Rust | `cargo` for `*-pc-windows-msvc`, linked by `lld-link` | Same runtime and SDK as C++ |
| Flutter, Dart side | Flutter's own `flutter assemble` targets in an overlay of the SDK | Plugins, native assets, and defines behave as in the official build |
| Flutter, compiler | `gen_snapshot` built for macOS by `winbuild gen-snapshot`; without it, `gen_snapshot.exe` in Wine | Google publishes it for Windows only |
| Flutter, runner and plugins | The app's own CMake files and install rules | Files that plugins bring along are not lost |
| .NET | `dotnet publish -r win-<arch>` | Works on macOS as it is |
| Resource scripts (`.rc`) | `lib/rc.py` converts to UTF-8 for `clang` and `llvm-rc` | `llvm-rc` silently loses text in legacy code pages |
| Installers | `makensis` for NSIS, `ISCC.exe` in Wine for Inno Setup | Inno Setup exists for Windows only |
| Signing | `osslsigncode`, or a command you set in `WINBUILD_SIGN_COMMAND` | Replaces `signtool.exe` |

### The Flutter compiler

`winbuild gen-snapshot` downloads the Dart sources of your Flutter version, applies `toolchain/gen_snapshot/dart.patch`, and builds them with Xcode. It installs the result only if the snapshot hash is in `flutter_windows.dll` and the output for `toolchain/gen_snapshot/check.dart` is byte for byte the same as that of the official Windows compiler. Where Wine cannot run, it compares with the hashes in `toolchain/gen_snapshot/official.txt`; for a version that is not listed there it installs with a warning, and `winbuild doctor` shows `unchecked`.

## Rules

- **Success means checked.** Output goes to a staging folder and must pass `lib/pe_gate.py` before it is published. If it fails, the previous output stays. The commands that run one tool directly, such as `winbuild cargo`, and your own recipes in `$WINBUILD_HOME/recipes` are reported as `verified: false`.
- **No runtime to install.** By default, the C++ runtime is linked in, and the UCRT is the one that Windows 10 and later include. `WINBUILD_CRT=dynamic|static` changes this.
- **Your files stay yours.** winbuild adds its Windows files to an overlay and never changes the sources of your Flutter SDK, although Flutter may update its own `bin/cache`. In an output folder, winbuild removes only files that it created, except in `data/flutter_assets`, which a Flutter build replaces completely.
- **Parallel builds are safe.** Shared parts are guarded by kernel locks, which disappear with the process that held them.
- **The Mac stays usable.** All builds share one pool of compile jobs (cores minus 2) and run at low priority. Set `WINBUILD_JOBS` and `WINBUILD_NICE` to change that. cargo and Ninja follow the pool; linking, `flutter assemble`, and `dotnet` do not.
- **Install only what is used.** Of LLVM, only the needed files are unpacked. LLVM, Wine, Inno Setup, and the UCRT must match a pinned SHA-256.
- **Caches can go.** `winbuild gc` removes caches of projects that are gone or have not been built for 30 days. It never deletes build output.

## Command line contract

- `WB_COMMANDS` in `lib/cli.sh` is the list of commands. Help and dispatch read it.
- With `--json`, stdout holds one object that matches `schema/winbuild.result.v1.json`. Tool output goes to `$WINBUILD_HOME/logs/<run-id>/output.log`; the last 50 runs are kept.
- `CATALOG` in `lib/cli_report.py` defines error codes, exit codes, and what can be retried. Exit codes of the tools underneath are never passed on.
- winbuild does not guess. Several projects in a folder give a list of choices, and an unsupported one gives the reason.
- Before a step that needs Wine, winbuild checks whether the sandbox allows it. If not, it exits with 10 and the command to run outside.
- Exit code 9 means that a person has to decide, for example about Microsoft's license terms.

## Files

| Path | Content |
|---|---|
| `bin/winbuild` | Entry point |
| `lib/cli.sh`, `cli_report.py`, `detect.py`, `sandbox_probe.py` | Command line, results, detection |
| `lib/build.sh`, `publish.sh`, `pe_gate.py` | Stage, check, publish |
| `lib/env.sh`, `jobserver.py` | Environment, locks, Wine, shared job pool |
| `lib/bootstrap.sh`, `doctor.sh`, `gc.sh` | Install, check, clean up |
| `lib/flutter*.sh`, `gen_snapshot.sh`, `rust.sh`, `cmake.sh`, `dotnet.sh`, `rc.py` | One module per kind of project |
| `lib/nsis.sh`, `inno.sh`, `sign.sh` | Installers and signing |
| `lib/windows_test.ps1` | Starts a build on any Windows PC and writes a report with a screenshot |
| `toolchain/` | CMake toolchain file, version pins, the Dart patch |
| `skills/winbuild/SKILL.md` | Instructions for coding agents |
| `tests/` | One test per module; `tests/run.sh` runs all |

`winbuild test` runs a build on a Windows runner of GitHub Actions through `.github/workflows/windows-test.yml`. That can cost money, so it does nothing until you set `WINBUILD_TEST_REPO` to a private repository of your own.
