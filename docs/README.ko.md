<p align="center">
  <img src="images/hero.svg" alt="winbuild: 맥에서 만드는 Windows 앱. 가상 머신도 Windows PC도 없이 명령 한 줄로." width="100%">
</p>

<p align="center">
  <a href="../README.md">English</a> · <b>한국어</b> · <a href="README.ja.md">日本語</a> · <a href="README.zh-CN.md">简体中文</a> · <a href="README.es.md">Español</a>
</p>

## AI로 바로 설치하기

내 프로젝트 폴더에서 코딩 에이전트에 아래 글을 붙여넣으세요. 설치부터 빌드까지 알아서 합니다.

```text
https://github.com/ezBuilder/winbuild/blob/main/docs/AGENT_INSTALL.md 를 따라 winbuild를 설치해 줘.
그다음 이 폴더의 프로젝트를 Windows용(x64, arm64)으로 빌드하고, 파일이 어디 있는지 알려 줘.
전부 직접 하고, 사용권 동의나 비밀번호가 필요할 때만 나한테 물어봐.
```

보통은 Microsoft 사용권에 동의하는지만 답하면 됩니다. 나머지는 에이전트가 합니다. Xcode, Homebrew, CMake, Ninja, Flutter만 있는 상태에서 시험했을 때 약 10분 만에 x64와 arm64용 Flutter 앱이 완성됐습니다.

## winbuild

winbuild는 Flutter, Rust, C++, .NET 프로젝트를 애플 실리콘 맥에서 바로 Windows 프로그램과 설치본으로 만듭니다. 진짜 Microsoft C++ 런타임과 Windows SDK를 쓰고, 맥에서 그대로 도는 도구로 컴파일하며, 모든 파일을 검사한 뒤에만 빌드가 성공했다고 알립니다.

- **명령 한 줄.** `winbuild build <폴더>`가 어떤 프로젝트인지 알아내서 빌드합니다.
- **x64, arm64, x86.** `--arch x64,arm64`처럼 한 번에 여러 개를 만듭니다.
- **조용히 깨지지 않습니다.** DLL이 빠졌거나, 아키텍처가 다르거나, 파일이 잘렸으면 오류로 처리하고 이전 결과물을 그대로 둡니다.
- **스크립트와 코딩 에이전트에 맞췄습니다.** `--json`을 붙이면 만든 파일, 줄 번호가 있는 오류, 다음에 실행할 명령을 담은 객체 하나만 출력합니다.

<p align="center">
  <img src="images/build.svg" alt="터미널: winbuild가 Rust 프로그램을 x64와 arm64로 빌드하고 둘 다 검사를 통과한 모습." width="760">
</p>

## 직접 설치하기

애플 실리콘 맥, [Homebrew](https://brew.sh), [Rust](https://rustup.rs), 여유 공간 10GB가 필요합니다. 설치가 끝난 도구는 약 3GB를 차지합니다.

```bash
git clone https://github.com/ezBuilder/winbuild.git ~/.local/share/winbuild
mkdir -p ~/.local/bin && ln -s ~/.local/share/winbuild/bin/winbuild ~/.local/bin/winbuild
brew install cmake ninja makensis
winbuild bootstrap
```

`bootstrap`은 무엇이든 내려받기 전에 멈추고 Microsoft 사용권 조항을 보여 줍니다. 동의한다면 `winbuild bootstrap --accept-license`를 실행하세요. `~/.winbuild`에 수 GB를 내려받습니다. `sudo`는 필요 없고, 언제든 다시 실행해 설치를 고칠 수 있습니다. 그다음:

```bash
winbuild doctor
winbuild build path/to/your/app --arch x64,arm64
```

`winbuild`를 찾을 수 없다고 나오면 `~/.local/bin`을 `PATH`에 추가하세요. Flutter와 .NET 프로젝트에는 각각의 SDK도 필요합니다(`brew install --cask flutter`, `brew install dotnet`).

**Inno Setup:** Wine으로 실행하므로 Rosetta가 필요합니다. `bootstrap` 전에 `softwareupdate --install-rosetta`를 실행하거나, 설치한 뒤 `bootstrap`을 다시 실행하세요. 아래 Flutter 작업까지 마치면 나머지는 Rosetta 없이 됩니다.

**Flutter:** Flutter 버전마다 한 번씩 `winbuild gen-snapshot path/to/your/app`을 실행하세요. Flutter의 Windows용 컴파일러를 맥용으로 만드는 작업이며 Xcode가 필요합니다. 그 뒤로는 Flutter 빌드에 Wine을 쓰지 않습니다.

## 만들 수 있는 것

| 프로젝트 | 아키텍처 | Wine 필요 |
|---|---|---|
| Flutter(플러그인, 네이티브 에셋 포함) | x64, arm64 | `gen-snapshot` 실행 뒤에는 불필요 |
| Rust | x64, arm64, x86 | 불필요 |
| CMake를 쓰는 C와 C++ | x64, arm64, x86 | 불필요 |
| .NET: 콘솔, WinForms, WPF | x64, arm64, x86 | 불필요 |
| NSIS 설치본 | 설치 프로그램 자체는 x86 | 불필요 |
| Inno Setup 설치본 | 스크립트 설정에 따름 | 필요 |

**지원하지 않는 것:** WinUI 3, MFC, C++/CLI, .NET Framework, Visual Studio C++ 프로젝트에는 Windows가 필요합니다. Go, Tauri, Electron은 아직 지원하지 않습니다. 이런 프로젝트는 빌드 도중에 실패하지 않고 처음부터 안 된다고 알려 줍니다.

## 실제 Windows에서 돌아갑니다

<p align="center">
  <img src="images/windows-11.jpg" alt="Windows 11에서 실행한 Flutter 시험 앱. 제목은 winbuild 확인이 모두 통과했다는 뜻이고, 아래에 sqlite3, shared_preferences, url_launcher, FFI, 비동기, 예외, 수학, JSON 결과가 있다." width="760">
</p>

맥에서 만든 Flutter 앱을 ARM용 Windows 11에서 실행한 화면입니다. Windows 11도 프로그램에는 자신을 "Windows 10"이라고 알립니다.

2026년 12월 23일, Windows 11 Pro ARM64(빌드 26300)에서 확인한 결과입니다.

| 맥에서 만든 것 | arm64 | x64(에뮬레이션) |
|---|---|---|
| Flutter: sqlite3, shared_preferences, url_launcher, FFI | 통과 | 통과 |
| C++20: 예외, 영어가 아닌 리소스 | 통과 | 통과 |
| Rust: 스레드, 유니코드 경로, 패닉 | 통과 | 통과 |
| .NET WPF | 통과 | 통과 |
| NSIS와 Inno Setup 설치본: 설치, 실행, 제거 | 통과 | 시험 안 함 |

인텔이나 AMD 프로세서가 있는 PC에서는 아직 실행해 보지 않았습니다. 출시 전에 직접 시험하세요.

## 작동 방식

<p align="center">
  <img src="images/pipeline.svg" alt="프로젝트를 맥용 도구로 빌드하고, 아키텍처, 빠진 DLL, 런타임, 파일 완전성, 메모리 보호를 검사한 뒤에만 내보낸다." width="100%">
</p>

MinGW가 아니라 MSVC ABI를 쓰므로 Visual Studio로 만든 프로그램과 같은 라이브러리를 쓸 수 있습니다. 기본 설정에서는 Visual C++ 재배포 패키지가 필요 없습니다. Flutter 앱은 Flutter의 `flutter assemble` 단계를 그대로 거칩니다. 구성 요소와 지키는 규칙은 [Architecture](ARCHITECTURE.md)(영어)에 있습니다.

## 코딩 에이전트에서 쓰기

winbuild는 서버가 아니라 명령과 짧은 스킬 파일입니다. 에이전트의 컨텍스트에는 짧은 설명만 남습니다. 필요할 때 [SKILL.md](../skills/winbuild/SKILL.md)(6KB)를 읽고, 명령 하나를 실행하고, JSON 객체 하나를 받습니다. 위에서 두 아키텍처를 빌드한 결과는 빌드 로그가 아무리 길어도 1.2KB입니다.

<p align="center">
  <img src="images/agent.svg" alt="실패한 빌드의 JSON 결과. 종료 코드, 오류 코드, 잘못된 곳의 파일과 줄, 메시지가 들어 있다." width="760">
</p>

에이전트가 스킬을 찾는 폴더에 연결하세요.

```bash
ln -s ~/.local/share/winbuild/skills/winbuild <skills-folder>/winbuild
```

[결과 스키마](../schema/winbuild.result.v1.json)와 종료 코드는 버전 1 안에서 바뀌지 않습니다. 샌드박스가 어떤 단계를 막으면, 밖에서 실행할 명령을 결과에 담아 줍니다.

## 명령

| 명령 | 하는 일 |
|---|---|
| `winbuild build [folder]` | 감지, 빌드, 검사 |
| `winbuild detect [folder]` | 무엇을 빌드할지 보여 주기 |
| `winbuild doctor` | 이 맥의 도구 점검 |
| `winbuild verify <folder>` | 다른 곳에서 만든 Windows 파일 검사 |
| `winbuild sign <folder>` | .pfx, 또는 직접 정한 HSM·클라우드 서명 명령으로 서명 |
| `winbuild gc --dry-run` | 지워서 공간을 늘릴 수 있는 것 보여 주기 |
| `winbuild explain <CODE>` | 오류 코드 설명 |
| `winbuild help` | 나머지 전부 |

**나만의 레시피.** `~/.winbuild/recipes/my-app.sh`에 스크립트를 두면 `winbuild my-app` 명령이 됩니다. DLL 세 개와 설치본처럼 여러 단계를 거치는 빌드에 쓰세요. 실패한 명령이 나오면 거기서 멈춥니다.

## 알아 둘 점

- **검사 통과가 실행 시험은 아닙니다.** 새 PC에서 시작하는 데 필요한 것이 다 있다는 뜻입니다. 출시 전에 Windows에서 실행해 보세요.
- **서명에는 본인의 인증서가 필요합니다.** 설치본 안의 제거 프로그램은 아직 서명하지 않습니다.
- **Wine에는 기한이 있습니다.** Wine에는 Rosetta가 필요한데, 이를 지원하는 마지막 버전이 macOS 27입니다. Wine이 꼭 필요한 것은 Inno Setup뿐이니 새 설치본은 NSIS로 만드세요.
- **Microsoft 조항은 직접 읽고 동의해야 합니다.** winbuild에는 Microsoft 파일이 들어 있지 않고, 재배포하지도 않습니다. Windows가 아닌 컴퓨터에서 써도 되는지 밝힌 공개 문서는 찾지 못했으니, 본인 상황에 맞는지 읽어 보세요.

## 기여

버그 신고와 풀 리퀘스트를 환영합니다. 테스트 방법은 [CONTRIBUTING.md](../CONTRIBUTING.md)(영어)에 있습니다.

winbuild는 [MIT 라이선스](../LICENSE)로 배포합니다. 라이선스가 다른 부분은 [Third-party notices](../THIRD_PARTY_NOTICES.md)에 있습니다. winbuild는 Microsoft, Google, Apple과 관계가 없습니다.
