<p align="center">
  <img src="images/hero.svg" alt="winbuild：在 Mac 上构建 Windows 应用。无需虚拟机，无需 Windows 电脑，只要一条命令。" width="100%">
</p>

<p align="center">
  <a href="../README.md">English</a> · <a href="README.ko.md">한국어</a> · <a href="README.ja.md">日本語</a> · <b>简体中文</b> · <a href="README.es.md">Español</a>
</p>

## 用 AI 安装

在你的项目文件夹中，把下面这段话粘贴给你的编程代理。它会完成从安装到构建的全部工作。

```text
请按照 https://github.com/ezBuilder/winbuild/blob/main/docs/AGENT_INSTALL.md 安装 winbuild。
然后把这个文件夹里的项目构建成 Windows 版本（x64 和 arm64），并告诉我文件在哪里。
所有步骤都由你完成，只有涉及许可条款或密码时才问我。
```

通常你只需要回答是否接受 Microsoft 的许可条款，其余的由代理完成。在只有 Xcode、Homebrew、CMake、Ninja 和 Flutter 的环境中测试时，大约 10 分钟就得到了 x64 和 arm64 的 Flutter 应用。

## winbuild

winbuild 可以直接在 Apple 芯片的 Mac 上，把 Flutter、Rust、C++ 或 .NET 项目构建成 Windows 程序和安装包。它使用真正的 Microsoft C++ 运行时和 Windows SDK，用在 macOS 上原生运行的工具进行编译，并且在检查完每一个文件之后才认定构建成功。

- **一条命令。** `winbuild build <folder>` 会识别出项目类型并完成构建。
- **x64、arm64 和 x86。** 用 `--arch x64,arm64` 一次构建多个架构。
- **不会悄无声息地出问题。** 缺少 DLL、架构错误或文件被截断都算作错误，之前的输出会原样保留。
- **为脚本和编程代理而设计。** `--json` 只输出一个对象，包含生成的文件、带行号的错误以及下一步应运行的命令。

<p align="center">
  <img src="images/build.svg" alt="终端：winbuild 为 x64 和 arm64 构建一个 Rust 程序，两者都通过了检查。" width="760">
</p>

## 手动安装

你需要一台 Apple 芯片的 Mac、[Homebrew](https://brew.sh)、[Rust](https://rustup.rs) 和 10 GB 可用空间。安装好的工具大约占用 3 GB。

```bash
git clone https://github.com/ezBuilder/winbuild.git ~/.local/share/winbuild
mkdir -p ~/.local/bin && ln -s ~/.local/share/winbuild/bin/winbuild ~/.local/bin/winbuild
brew install cmake ninja makensis
winbuild bootstrap
```

`bootstrap` 在下载任何内容之前会停下来，向你展示 Microsoft 的许可条款。如果你接受这些条款，请运行 `winbuild bootstrap --accept-license`。它会向 `~/.winbuild` 下载数 GB 内容，不需要 `sudo`，并且可以随时重新运行以修复安装。然后：

```bash
winbuild doctor
winbuild build path/to/your/app --arch x64,arm64
```

如果提示找不到 `winbuild`，请把 `~/.local/bin` 添加到 `PATH`。Flutter 和 .NET 项目还需要各自的 SDK（`brew install --cask flutter`、`brew install dotnet`）。

**Inno Setup：** 它在 Wine 中运行，而 Wine 需要 Rosetta。请在 `bootstrap` 之前运行 `softwareupdate --install-rosetta`，或在安装后再次运行 `bootstrap`。完成下面的 Flutter 步骤后，其他功能都不需要 Rosetta。

**Flutter：** 每个 Flutter 版本运行一次 `winbuild gen-snapshot path/to/your/app`。它会为 macOS 构建 Flutter 的 Windows 编译器，这一步需要 Xcode，此后 Flutter 构建就不再使用 Wine。

## 可以构建什么

| 项目 | 架构 | 是否需要 Wine |
|---|---|---|
| Flutter，含插件和原生资源 | x64、arm64 | 运行 `gen-snapshot` 之后不需要 |
| Rust | x64、arm64、x86 | 不需要 |
| 使用 CMake 的 C 和 C++ | x64、arm64、x86 | 不需要 |
| .NET：控制台、WinForms、WPF | x64、arm64、x86 | 不需要 |
| NSIS 安装包 | 安装程序本身为 x86 | 不需要 |
| Inno Setup 安装包 | 取决于脚本中的设置 | 需要 |

**不支持：** WinUI 3、MFC、C++/CLI、.NET Framework 和 Visual Studio C++ 项目需要 Windows。Go、Tauri 和 Electron 暂不支持。winbuild 会立即告诉你，而不是构建到一半才失败。

## 在真实的 Windows 上运行

<p align="center">
  <img src="images/windows-11.jpg" alt="Windows 11 上的 Flutter 测试应用。标题表示 winbuild 的检查全部通过；下方是 sqlite3、shared_preferences、url_launcher、FFI、异步、异常、数学运算和 JSON 的结果。" width="760">
</p>

在 Mac 上构建的 Flutter 应用，运行在 ARM 版 Windows 11 上。韩文标题的意思是“winbuild 检查：全部通过”。Windows 对程序仍然报告自己是“Windows 10”。

2026 年 12 月 23 日在 Windows 11 Pro ARM64（内部版本 26300）上的测试结果：

| 在 Mac 上构建的内容 | arm64 | x64（模拟运行） |
|---|---|---|
| 使用 sqlite3、shared_preferences、url_launcher 和 FFI 的 Flutter | 通过 | 通过 |
| 使用异常和非英语资源的 C++20 | 通过 | 通过 |
| 使用线程、Unicode 路径和 panic 的 Rust | 通过 | 通过 |
| .NET WPF | 通过 | 通过 |
| NSIS 和 Inno Setup 安装包：安装、运行、卸载 | 通过 | 未测试 |

winbuild 尚未在使用 Intel 或 AMD 处理器的电脑上运行过。发布之前请在这类电脑上测试。

## 工作原理

<p align="center">
  <img src="images/pipeline.svg" alt="项目先用 Mac 原生工具构建，再检查架构、缺失的 DLL、运行时、完整性和内存保护，通过之后才发布。" width="100%">
</p>

程序使用 MSVC ABI 而不是 MinGW，因此可以使用与 Visual Studio 构建的程序相同的库。默认情况下不需要 Visual C++ Redistributable。Flutter 应用走的是 Flutter 自身的 `flutter assemble` 步骤。[架构文档](ARCHITECTURE.md)介绍了各个组成部分及其背后的规则。

## 面向编程代理

winbuild 是一条命令加一个简短的技能文件，而不是一个服务器。代理在上下文中只保留一段简短的描述。当任务需要时，它读取 [SKILL.md](../skills/winbuild/SKILL.md)（6 KB），运行一条命令，然后得到一个 JSON 对象。对于上面的双架构构建，这个对象为 1.2 KB，无论构建日志有多长。

<p align="center">
  <img src="images/agent.svg" alt="一次失败构建的 JSON 结果，包含退出码、错误代码，以及出错的文件、行号和错误信息。" width="760">
</p>

把这个技能链接到你的代理查找技能的文件夹：

```bash
ln -s ~/.local/share/winbuild/skills/winbuild <skills-folder>/winbuild
```

[结果模式](../schema/winbuild.result.v1.json)和退出码在版本 1 内保持稳定。如果沙箱阻止了某个步骤，结果中会说明应在沙箱外运行哪条命令。

## 命令

| 命令 | 作用 |
|---|---|
| `winbuild build [folder]` | 识别、构建、检查 |
| `winbuild detect [folder]` | 显示将要构建什么 |
| `winbuild doctor` | 检查这台 Mac 上的工具 |
| `winbuild verify <folder>` | 检查在别处构建的 Windows 文件 |
| `winbuild sign <folder>` | 使用 .pfx 签名，或使用你自己的 HSM 或云签名命令 |
| `winbuild gc --dry-run` | 显示可以删除哪些内容以释放空间 |
| `winbuild explain <CODE>` | 解释错误代码 |
| `winbuild help` | 其他所有内容 |

**自定义配方。** 把脚本放在 `~/.winbuild/recipes/my-app.sh`，它就成为 `winbuild my-app`。适用于包含多个步骤的构建，例如三个 DLL 加一个安装包。遇到失败的命令时，配方会立即停止。

## 须知

- **通过检查不等于做过运行测试。** 它表示程序具备在一台干净的电脑上启动所需的东西。发布之前请在 Windows 上运行它。
- **签名需要你自己的证书。** winbuild 目前还不会对安装包内的卸载程序签名。
- **Wine 有终止期限。** 它需要 Rosetta，而 macOS 27 是为其支持 Rosetta 的最后一个版本。只有 Inno Setup 依赖它，因此新的安装包请选择 NSIS。
- **Microsoft 的条款需要你自己接受。** winbuild 不包含也不再分发 Microsoft 的文件。我们没有找到关于这些条款是否允许在未运行 Windows 的计算机上使用的公开说明，因此请针对你的情况自行阅读。

## 参与贡献

欢迎提交错误报告和拉取请求。[CONTRIBUTING.md](../CONTRIBUTING.md) 说明了如何运行测试。

winbuild 依据 [MIT 许可证](../LICENSE)发布。[第三方声明](../THIRD_PARTY_NOTICES.md)列出了采用其他许可证的部分。winbuild 与 Microsoft、Google 或 Apple 均无关联。
