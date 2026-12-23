<p align="center">
  <img src="docs/images/hero.svg" alt="winbuild: Windows apps, built on your Mac. No virtual machine, no Windows PC, one command." width="100%">
</p>

<p align="center">
  <b>English</b> · <a href="docs/README.ko.md">한국어</a> · <a href="docs/README.ja.md">日本語</a> · <a href="docs/README.zh-CN.md">简体中文</a> · <a href="docs/README.es.md">Español</a>
</p>

## Install it with AI

Paste this into your coding agent, in the folder of your project. It installs everything and builds your app.

```text
Install winbuild by following https://github.com/ezBuilder/winbuild/blob/main/docs/AGENT_INSTALL.md
Then build the project in this folder for Windows (x64 and arm64) and tell me where the files are.
Do everything yourself. Ask me only about license terms or passwords.
```

Usually you only have to say whether you accept Microsoft's license terms. The agent does the rest. In our test, a Mac with only Xcode, Homebrew, CMake, Ninja, and Flutter had a finished Flutter app for x64 and arm64 after about 10 minutes.

## winbuild

winbuild turns a Flutter, Rust, C++, or .NET project into Windows programs and installers, directly on an Apple silicon Mac. It uses the real Microsoft C++ runtime and Windows SDK, compiles with tools that run natively on macOS, and checks every file before it calls the build a success.

- **One command.** `winbuild build <folder>` finds out what the project is and builds it.
- **x64, arm64, and x86.** Build several at once with `--arch x64,arm64`.
- **No silent breakage.** A missing DLL, a wrong architecture, or a truncated file is an error, and your previous output stays in place.
- **Made for scripts and coding agents.** `--json` prints exactly one object with the files, the errors with line numbers, and the next command to run.

<p align="center">
  <img src="docs/images/build.svg" alt="Terminal: winbuild builds a Rust program for x64 and arm64, and both pass the check." width="760">
</p>

## Install it by hand

You need a Mac with Apple silicon, [Homebrew](https://brew.sh), [Rust](https://rustup.rs), and 10 GB of free space. The installed tools take about 3 GB.

```bash
git clone https://github.com/ezBuilder/winbuild.git ~/.local/share/winbuild
mkdir -p ~/.local/bin && ln -s ~/.local/share/winbuild/bin/winbuild ~/.local/bin/winbuild
brew install cmake ninja makensis
winbuild bootstrap
```

`bootstrap` stops and shows you Microsoft's license terms before it downloads anything. If you accept them, run `winbuild bootstrap --accept-license`. It downloads several GB into `~/.winbuild`, needs no `sudo`, and can be run again at any time to repair the installation. Then:

```bash
winbuild doctor
winbuild build path/to/your/app --arch x64,arm64
```

If `winbuild` is not found, add `~/.local/bin` to your `PATH`. Flutter and .NET projects also need their own SDK (`brew install --cask flutter`, `brew install dotnet`).

**Inno Setup:** it runs in Wine, which needs Rosetta. Run `softwareupdate --install-rosetta` before `bootstrap`, or run `bootstrap` again afterwards. Everything else works without Rosetta once the Flutter step below is done.

**Flutter:** run `winbuild gen-snapshot path/to/your/app` once per Flutter version. It builds Flutter's Windows compiler for macOS, which needs Xcode, and from then on Flutter builds do not use Wine.

## What it builds

| Project | Architectures | Needs Wine |
|---|---|---|
| Flutter, with plugins and native assets | x64, arm64 | No, after `gen-snapshot` |
| Rust | x64, arm64, x86 | No |
| C and C++ with CMake | x64, arm64, x86 | No |
| .NET: console, WinForms, WPF | x64, arm64, x86 | No |
| NSIS installers | the installer itself is x86 | No |
| Inno Setup installers | as set in the script | Yes |

**Not supported:** WinUI 3, MFC, C++/CLI, .NET Framework, and Visual Studio C++ projects need Windows. Go, Tauri, and Electron are not supported yet. winbuild says so right away instead of failing halfway.

## It runs on real Windows

<p align="center">
  <img src="docs/images/windows-11.jpg" alt="A Flutter test app on Windows 11. Its title says that all winbuild checks passed; below are results for sqlite3, shared_preferences, url_launcher, FFI, async, exceptions, math, and JSON." width="760">
</p>

A Flutter app built on a Mac, running on Windows 11 for ARM. The Korean heading says "winbuild check: all passed". Windows still reports itself as "Windows 10" to programs.

Results from December 23, 2026, on Windows 11 Pro ARM64 (build 26300):

| Built on the Mac | arm64 | x64, emulated |
|---|---|---|
| Flutter with sqlite3, shared_preferences, url_launcher, and FFI | Passed | Passed |
| C++20 with exceptions and non-English resources | Passed | Passed |
| Rust with threads, Unicode paths, and panics | Passed | Passed |
| .NET WPF | Passed | Passed |
| NSIS and Inno Setup installers: install, run, uninstall | Passed | Not tested |

winbuild has not been run on a PC with an Intel or AMD processor yet. Test on one before you release.

## How it works

<p align="center">
  <img src="docs/images/pipeline.svg" alt="A project is built with native Mac tools, checked for architecture, missing DLLs, runtime, completeness, and memory protection, and only then published." width="100%">
</p>

Programs use the MSVC ABI, not MinGW, so they work with the same libraries as programs built in Visual Studio. By default they do not need the Visual C++ Redistributable. Flutter apps go through Flutter's own `flutter assemble` steps. [Architecture](docs/ARCHITECTURE.md) explains the parts and the rules behind them.

## For coding agents

winbuild is a command with a short skill file, not a server. The agent keeps only a short description in its context. It reads [SKILL.md](skills/winbuild/SKILL.md) (6 KB) when a task needs it, runs one command, and gets one JSON object back. For the two-architecture build above that object is 1.2 KB, however long the build log is.

<p align="center">
  <img src="docs/images/agent.svg" alt="JSON result of a failed build with the exit code, the error code, and the file, line, and message of the mistake." width="760">
</p>

Link the skill into the folder where your agent looks for skills:

```bash
ln -s ~/.local/share/winbuild/skills/winbuild <skills-folder>/winbuild
```

The [result schema](schema/winbuild.result.v1.json) and the exit codes are stable within version 1. If a sandbox blocks a step, the result says which command to run outside it.

## Commands

| Command | What it does |
|---|---|
| `winbuild build [folder]` | Detect, build, check |
| `winbuild detect [folder]` | Show what would be built |
| `winbuild doctor` | Check the tools on this Mac |
| `winbuild verify <folder>` | Check Windows files built elsewhere |
| `winbuild sign <folder>` | Sign with a .pfx, or with your own HSM or cloud signing command |
| `winbuild gc --dry-run` | Show what can be deleted to free space |
| `winbuild explain <CODE>` | Explain an error code |
| `winbuild help` | Everything else |

**Your own recipes.** Put a script at `~/.winbuild/recipes/my-app.sh` and it becomes `winbuild my-app`. Use this for builds with several steps, such as three DLLs and an installer. A recipe stops at the first command that fails.

## Good to know

- **A passed check is not a test run.** It means that the program has what it needs to start on a clean PC. Run it on Windows before you release it.
- **Signing needs your own certificate.** winbuild does not sign the uninstaller inside an installer yet.
- **Wine has an end date.** It needs Rosetta, and macOS 27 is the last version that supports Rosetta for it. Only Inno Setup depends on it, so choose NSIS for new installers.
- **Microsoft's terms are yours to accept.** winbuild does not contain or redistribute Microsoft files. We found no public statement on whether the terms allow use on a computer that does not run Windows, so read them for your case.

## Contributing

Bug reports and pull requests are welcome. [CONTRIBUTING.md](CONTRIBUTING.md) explains how to run the tests.

winbuild is available under the [MIT License](LICENSE). [Third-party notices](THIRD_PARTY_NOTICES.md) list the parts that have other licenses. winbuild is not affiliated with Microsoft, Google, or Apple.
