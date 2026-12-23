# Contributing

## Report a bug

Open an issue with:

- the command you ran and its result with `--json`
- the output of `winbuild doctor`
- the end of the log: `winbuild logs`
- the smallest project that shows the problem, if you can

Logs contain paths and can contain values you passed to the build. Look through them before you post them. Report security problems through **Security > Report a vulnerability**, not in an issue.

## Change the code

The code is Bash 3.2 (the version macOS has) and Python 3 without packages. [Architecture](docs/ARCHITECTURE.md) lists the modules and the rules they keep.

Run the test for what you changed:

```bash
bash tests/cli.test.sh
```

`tests/run.sh` runs all of them. The tests need Rosetta (`softwareupdate --install-rosetta`) and the full toolchain from `winbuild bootstrap`, and some also need Flutter, .NET, and makensis.

- A fix comes with a test that fails without it.
- A build may only succeed if its output passed the check in `lib/pe_gate.py`.
- New commands go into `WB_COMMANDS` in `lib/cli.sh`, and new error codes into `CATALOG` in `lib/cli_report.py`. Help, dispatch, and `explain` read these tables.
- If you change what a command prints or accepts, update `skills/winbuild/SKILL.md`.
