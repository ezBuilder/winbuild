# Install winbuild (instructions for coding agents)

Your user asked you to install winbuild and usually also to build a project with it. Do every step yourself. Ask the user only where this page says so. All steps can be repeated safely.

**Requirements:** a Mac with Apple silicon (`uname -sm` prints `Darwin arm64`) and 10 GB of free space. On any other computer, stop and say that winbuild does not run there. Run the steps outside a sandbox that blocks the network or writing to the home folder. The user asked for the installation, so do not ask again about its size or its tools.

1. **Get the code.** If `~/.local/share/winbuild` exists, run `git -C ~/.local/share/winbuild pull --ff-only`. Otherwise:

   ```bash
   git clone https://github.com/ezBuilder/winbuild.git ~/.local/share/winbuild
   ```

2. **Link the command.** If `~/.local/bin/winbuild` already runs, keep it. If it is a broken link, replace it.

   ```bash
   mkdir -p ~/.local/bin
   [ -e ~/.local/bin/winbuild ] || ln -s ~/.local/share/winbuild/bin/winbuild ~/.local/bin/winbuild
   ```

   If `~/.local/bin` is not on `PATH`, use the full path `~/.local/bin/winbuild` in the steps below, and tell the user at the end which line to add to their shell profile.

3. **Install the tools that are missing.**
   - `brew install cmake ninja`, and for an NSIS project (`.nsi`) also `makensis`. If Homebrew itself is missing, ask the user to install it from https://brew.sh, because it needs their password.
   - rustup, which every installation needs, if neither `rustup` nor `${CARGO_HOME:-~/.cargo}/bin/rustup` exists. Homebrew's `rust` is not enough, but may stay. `curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y`
   - Only for a Flutter project: `brew install --cask flutter`. Only for a .NET project: `brew install dotnet`.

4. **Install the toolchain.** This downloads several GB, so allow it at least 30 minutes, or run it in the background if your commands have a time limit. It also installs `xwin` with cargo, `osslsigncode` with Homebrew, and the Windows targets of rustup.

   ```bash
   winbuild bootstrap --json
   ```

   Exit code 9 means that Microsoft's license terms have to be accepted. **Show the user the links from `error.message` and wait for their answer.** Only if they agree, run `winbuild bootstrap --json --accept-license`. Never accept the terms for them.

5. **Check it.** Run `winbuild doctor --json`. If `ok` is true, go on: tools marked `NONE` are optional. Otherwise run what it suggests. If bootstrap skipped Wine because Rosetta is missing, that matters only for Inno Setup projects (`.iss`); for those, ask the user to run `softwareupdate --install-rosetta`, then run step 4 again.

6. **Remember it.** If you load skills from a folder, link winbuild into it (create the folder if it is missing), so that you can use winbuild in later sessions without this page. For example:

   ```bash
   mkdir -p ~/.agents/skills
   [ -e ~/.agents/skills/winbuild ] || ln -s ~/.local/share/winbuild/skills/winbuild ~/.agents/skills/winbuild
   ```

7. **Build.** Read `~/.local/share/winbuild/skills/winbuild/SKILL.md`. For a Flutter project, first run `winbuild gen-snapshot <folder> --json` once. It needs Xcode and takes about 5 minutes. After that, Flutter builds do not use Wine. Then:

   ```bash
   winbuild build <folder> --arch x64,arm64 --json
   ```

   If the folder holds no project, skip this step and say that winbuild is ready.

**Report to the user:** where the Windows files are, and that they passed the check but have not been run on Windows yet.
