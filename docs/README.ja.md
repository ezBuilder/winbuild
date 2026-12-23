<p align="center">
  <img src="images/hero.svg" alt="winbuild: Mac で作る Windows アプリ。仮想マシンも Windows PC も使わず、コマンド 1 つで。" width="100%">
</p>

<p align="center">
  <a href="../README.md">English</a> · <a href="README.ko.md">한국어</a> · <b>日本語</b> · <a href="README.zh-CN.md">简体中文</a> · <a href="README.es.md">Español</a>
</p>

## AI でインストールする

プロジェクトのフォルダーで、コーディングエージェントに次の文を貼り付けてください。インストールからビルドまで自動で行います。

```text
https://github.com/ezBuilder/winbuild/blob/main/docs/AGENT_INSTALL.md に従って winbuild をインストールして。
そのあと、このフォルダーのプロジェクトを Windows 向け (x64 と arm64) にビルドして、ファイルの場所を教えて。
作業はすべて自分で進めて、ライセンスへの同意やパスワードが必要なときだけ私に聞いて。
```

通常、あなたが答えるのは Microsoft のライセンス条項に同意するかどうかだけです。残りはエージェントが行います。Xcode、Homebrew、CMake、Ninja、Flutter だけがある状態でのテストでは、約 10 分で x64 と arm64 向けの Flutter アプリが完成しました。

## winbuild

winbuild は、Flutter、Rust、C++、.NET のプロジェクトを、Apple シリコン搭載の Mac 上で直接 Windows のプログラムとインストーラーにします。本物の Microsoft C++ ランタイムと Windows SDK を使い、macOS でネイティブに動くツールでコンパイルし、すべてのファイルを検査してからビルド成功と判定します。

- **コマンドは 1 つ。** `winbuild build <folder>` がプロジェクトの種類を判別してビルドします。
- **x64、arm64、x86。** `--arch x64,arm64` で複数を一度にビルドできます。
- **気づかないうちに壊れません。** DLL の不足、アーキテクチャの誤り、途中で切れたファイルはエラーになり、以前の出力はそのまま残ります。
- **スクリプトとコーディングエージェント向け。** `--json` を付けると、ファイル、行番号付きのエラー、次に実行するコマンドを含むオブジェクトを 1 つだけ出力します。

<p align="center">
  <img src="images/build.svg" alt="ターミナル: winbuild が Rust プログラムを x64 と arm64 向けにビルドし、両方が検査に合格する。" width="760">
</p>

## 手動でインストールする

必要なものは、Apple シリコン搭載の Mac、[Homebrew](https://brew.sh)、[Rust](https://rustup.rs)、10 GB の空き容量です。インストールされるツールは約 3 GB を使います。

```bash
git clone https://github.com/ezBuilder/winbuild.git ~/.local/share/winbuild
mkdir -p ~/.local/bin && ln -s ~/.local/share/winbuild/bin/winbuild ~/.local/bin/winbuild
brew install cmake ninja makensis
winbuild bootstrap
```

`bootstrap` は、何かをダウンロードする前に停止して Microsoft のライセンス条項を表示します。同意する場合は `winbuild bootstrap --accept-license` を実行してください。数 GB を `~/.winbuild` にダウンロードします。`sudo` は不要で、インストールを修復したいときはいつでも再実行できます。続けて次を実行します。

```bash
winbuild doctor
winbuild build path/to/your/app --arch x64,arm64
```

`winbuild` が見つからない場合は、`~/.local/bin` を `PATH` に追加してください。Flutter と .NET のプロジェクトでは、それぞれの SDK も必要です (`brew install --cask flutter`、`brew install dotnet`)。

**Inno Setup:** Wine 上で動作し、Wine には Rosetta が必要です。`bootstrap` の前に `softwareupdate --install-rosetta` を実行するか、インストール後に `bootstrap` をもう一度実行してください。下の Flutter の手順を済ませれば、それ以外は Rosetta なしで動作します。

**Flutter:** Flutter のバージョンごとに 1 回、`winbuild gen-snapshot path/to/your/app` を実行してください。Flutter の Windows 向けコンパイラを macOS 用にビルドします。これには Xcode が必要で、以後の Flutter のビルドでは Wine を使いません。

## ビルドできるもの

| プロジェクト | アーキテクチャ | Wine の要否 |
|---|---|---|
| Flutter (プラグインとネイティブアセットを含む) | x64, arm64 | 不要 (`gen-snapshot` の実行後) |
| Rust | x64, arm64, x86 | 不要 |
| CMake を使う C と C++ | x64, arm64, x86 | 不要 |
| .NET: コンソール、WinForms、WPF | x64, arm64, x86 | 不要 |
| NSIS インストーラー | インストーラー自体は x86 | 不要 |
| Inno Setup インストーラー | スクリプトの設定どおり | 必要 |

**非対応:** WinUI 3、MFC、C++/CLI、.NET Framework、Visual Studio の C++ プロジェクトには Windows が必要です。Go、Tauri、Electron はまだ対応していません。winbuild は途中で失敗するのではなく、最初にそのことを伝えます。

## 実際の Windows で動きます

<p align="center">
  <img src="images/windows-11.jpg" alt="Windows 11 上の Flutter テストアプリ。タイトルは winbuild の検査がすべて合格したことを示し、その下に sqlite3、shared_preferences、url_launcher、FFI、非同期、例外、数学、JSON の結果が並んでいる。" width="760">
</p>

Mac でビルドした Flutter アプリが、Windows 11 for ARM で動いているところです。韓国語の見出しは「winbuild の検査: すべて合格」という意味です。Windows は現在もプログラムに対して自身を「Windows 10」と報告します。

以下は 2026 年 12 月 23 日に Windows 11 Pro ARM64 (ビルド 26300) で得た結果です。

| Mac でビルドしたもの | arm64 | x64 (エミュレーション) |
|---|---|---|
| sqlite3、shared_preferences、url_launcher、FFI を使う Flutter | 合格 | 合格 |
| 例外と英語以外のリソースを含む C++20 | 合格 | 合格 |
| スレッド、Unicode パス、パニックを扱う Rust | 合格 | 合格 |
| .NET WPF | 合格 | 合格 |
| NSIS と Inno Setup のインストーラー: インストール、実行、アンインストール | 合格 | 未テスト |

winbuild は、Intel や AMD のプロセッサを搭載した PC ではまだ実行していません。リリース前にそうした PC でテストしてください。

## 仕組み

<p align="center">
  <img src="images/pipeline.svg" alt="プロジェクトは Mac のネイティブツールでビルドされ、アーキテクチャ、DLL の不足、ランタイム、完全性、メモリ保護を検査されてから、はじめて出力される。" width="100%">
</p>

プログラムは MinGW ではなく MSVC ABI を使うため、Visual Studio でビルドしたプログラムと同じライブラリで動作します。デフォルトでは Visual C++ 再頒布可能パッケージは不要です。Flutter アプリは、Flutter 自身の `flutter assemble` の手順を通ります。構成要素とその背後にあるルールは [アーキテクチャ](ARCHITECTURE.md) で説明しています。

## コーディングエージェント向け

winbuild はサーバーではなく、短いスキルファイルが付いたコマンドです。エージェントがコンテキストに保持するのは短い説明だけです。タスクで必要になったときに [SKILL.md](../skills/winbuild/SKILL.md) (6 KB) を読み、コマンドを 1 つ実行して、JSON オブジェクトを 1 つ受け取ります。上の 2 アーキテクチャのビルドでは、ビルドログがどれだけ長くても、このオブジェクトは 1.2 KB です。

<p align="center">
  <img src="images/agent.svg" alt="失敗したビルドの JSON 結果。終了コード、エラーコード、誤りのあるファイル、行、メッセージが含まれている。" width="760">
</p>

エージェントがスキルを探すフォルダーに、スキルへのリンクを作成します。

```bash
ln -s ~/.local/share/winbuild/skills/winbuild <skills-folder>/winbuild
```

[結果のスキーマ](../schema/winbuild.result.v1.json) と終了コードは、バージョン 1 の間は変わりません。サンドボックスがある手順をブロックした場合は、サンドボックスの外で実行すべきコマンドが結果に示されます。

## コマンド

| コマンド | 内容 |
|---|---|
| `winbuild build [folder]` | 判別、ビルド、検査 |
| `winbuild detect [folder]` | 何がビルドされるかを表示 |
| `winbuild doctor` | この Mac のツールを確認 |
| `winbuild verify <folder>` | 別の場所でビルドした Windows ファイルを検査 |
| `winbuild sign <folder>` | .pfx、または独自の HSM やクラウドの署名コマンドで署名 |
| `winbuild gc --dry-run` | 空き容量を増やすために削除できるものを表示 |
| `winbuild explain <CODE>` | エラーコードを説明 |
| `winbuild help` | その他すべて |

**独自のレシピ。** スクリプトを `~/.winbuild/recipes/my-app.sh` に置くと、`winbuild my-app` というコマンドになります。3 つの DLL と 1 つのインストーラーのように、複数の手順があるビルドに使います。失敗したコマンドがあると、そこで停止します。

## 知っておくとよいこと

- **検査の合格はテスト実行ではありません。** クリーンな PC でプログラムの起動に必要なものがそろっている、という意味です。リリース前に Windows で実行してください。
- **署名には自分の証明書が必要です。** winbuild は、インストーラー内のアンインストーラーにはまだ署名しません。
- **Wine には期限があります。** Wine は Rosetta を必要とし、その用途で Rosetta に対応する最後のバージョンは macOS 27 です。Wine に依存するのは Inno Setup だけなので、新しいインストーラーには NSIS を選んでください。
- **Microsoft の条項への同意はあなた自身が行います。** winbuild は Microsoft のファイルを含まず、再配布もしません。Windows が動いていないコンピューターでの使用が条項で認められるかどうかについて、公開された見解は見つかりませんでした。ご自身のケースに当てはめて条項を読んでください。

## コントリビューション

バグ報告とプルリクエストを歓迎します。テストの実行方法は [CONTRIBUTING.md](../CONTRIBUTING.md) で説明しています。

winbuild は [MIT License](../LICENSE) で提供しています。ほかのライセンスが適用される部分は [サードパーティーに関する通知](../THIRD_PARTY_NOTICES.md) に記載しています。winbuild は Microsoft、Google、Apple とは関係ありません。
