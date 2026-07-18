# OpenRV — Windows 11 Docker ビルド環境 (VS2026 / CY2025)

`Dockerfile.Windows11-CY2025` は、クリーンな Windows 11 上で OpenRV
(本フォーク)をビルドするための**ツールチェーン専用 (env-only) Windows コンテナ**を
構築します。OpenRV 本体はイメージに焼き込まず、ソースを `docker run` 時に
マウントしてビルドします。

> ⚠ **このイメージは公開レジストリへ push しないでください。**
> Visual Studio Build Tools の EULA は公開 Docker イメージ共有を禁止し、既存の
> VS ライセンス保有を前提とします。Qt は LGPLv3、Blackmagic/AJA SDK は再配布禁止。
> 社内/プライベートレジストリ限定で運用してください。

## 検証済み構成

この repo の `_build/CMakeCache.txt` 実測と一致:

| 項目 | 値 |
|---|---|
| 生成器 | `Visual Studio 18 2026` (VS Build Tools 2026 / `VS_CHANNEL=18/stable`) |
| CMake | 4.2.3 |
| ツールセット | `-T` 無指定(生成器既定 v180)。MSVC は **14.50 にピン**(14.51 を一時無効化。Qt 6.5.3 非互換回避)、CPython のみ **v143/14.44**(PCbuild が v180 不可) |
| OpenRV | **v4.0.0**(upstream AcademySoftwareFoundation/OpenRV 追従) |
| VFX プラットフォーム | CY2025 (Qt 6.5.3 / Python 3.11.9 / OCIO 2.4.2 / Boost 1.85.0 / **FFmpeg 8 (n8.0)**) |
| ベースイメージ | `mcr.microsoft.com/windows/servercore:ltsc2022` |
| ソースブランチ | `dockerfiles-windows11-v4`(OpenRV v4.0.0 + VS2026/CY2025 パッチ内包) |

`VS2022` で試す場合は `--build-arg VS_CHANNEL=17/release` +
`-e CMAKE_GENERATOR="Visual Studio 17 2022"`。ただし**本フォークでは未検証**で、
VS2025 固有パッチ(boost ラッパー等)の挙動も要確認です。

## ホスト前提条件 (一度だけ)

0. **UEFI/BIOS で CPU 仮想化 (Intel VT-x / AMD SVM) を有効化。** Hyper-V(Windows
   コンテナに必須)が動く前提。Task Manager → パフォーマンス → CPU →「仮想化」が
   「無効」なら、再起動して UEFI で `Intel Virtualization Technology` または
   `SVM Mode` を ON にする。確認:
   ```powershell
   (Get-CimInstance Win32_Processor).VirtualizationFirmwareEnabled  # True を期待
   ```
1. **Windows 11 Pro/Enterprise**(Home は Windows コンテナ非対応)で **Hyper-V +
   Containers** 機能を有効化(Docker Desktop インストーラが自動で行う。手動なら
   管理者 PowerShell で `Enable-WindowsOptionalFeature -Online -FeatureName
   Microsoft-Hyper-V,Containers -All` → 再起動)。
2. **Docker Desktop** を導入(`winget install -e --id Docker.DockerDesktop`)し、
   タスクトレイ → **「Switch to Windows containers」**(または
   `& "$env:ProgramFiles\Docker\Docker\DockerCli.exe" -SwitchWindowsEngine`)。
   確認: `docker info` の `OSType` が `windows`。
3. コンテナのストレージ上限を引き上げる。`C:\ProgramData\docker\config\daemon.json`:
   ```json
   { "storage-opts": ["size=127GB"] }
   ```
   既定の 20GB では VS Build Tools が入りません(イメージは実測 23.6GB)。
   process 分離が `0xc0370101` で失敗する場合は `{"exec-opts":["isolation=hyperv"]}` を追加。
   編集後 Docker Desktop を Restart。
4. ホストが Win11 24H2 未満なら `ltsc2022`(既定)のまま。`ltsc2025` は 24H2+ のみ。

## イメージのビルド

リポジトリルートから(ビルドコンテキストは `dockerfiles/`):

```powershell
docker build -m 2GB `
  -f dockerfiles/Dockerfile.Windows11-CY2025 `
  -t openrv-buildenv:vs2026-cy2025 `
  dockerfiles
```

`-m 2GB` は VS インストーラに必要(既定 1GB では失敗)。初回は数十分かかります。

## OpenRV をビルドする

**ホストの `_build` を再利用しないこと。** ホストの `_build` は `CMakeCache.txt` が
ホスト側 VS のパス(`D:/Program Files/Microsoft Visual Studio/18/...`)を指しており、
コンテナで再利用すると壊れます。クリーン/独立ビルドのため、ビルドは名前付きボリューム、
成果物(`_install`)はホストの出力先に出します。

> ⚠ **ソースは書き込み可能でマウントすること(`:ro` 不可)。** OpenRV の configure は
> ソースツリー内に `*.mu.tmp`→`*.mu`(`maya_tools.mu` 等、`.gitignore` 済みなので git は
> 汚れない)を `CONFIGURE_FILE` で生成し、git submodule の `core.worktree` も書き換えます。
> `:ro` だと `System Error: Permission denied` で `Configuring incomplete` になります。
> これはネイティブビルドでも起きる正規挙動で、ハーメチック性(=ビルドツールの隔離)は
> 損なわれません。ホスト repo の tracked ファイルは変更されません。

```powershell
docker run --rm --cpu-count 6 --memory 48g `
  -e RV_PYSIDE_SKIP_WEBENGINE_CHECK=1 `   <# servercore は Media Foundation 非搭載のため WebEngine import チェックをスキップ #> `
  -v D:\GitHub\OpenRV-build:C:\src `      <# ソース(書込可。configure が gitignore済み *.mu を生成。submodule 取得済み前提) #> `
  -v openrv-build:C:\build `              <# ビルド(名前付きボリューム。再実行で依存を再利用) #> `
  -v D:\rv-install:C:\out `               <# 成果物 _install の出力先(QA 機へコピー) #> `
  openrv-buildenv:vs2026-cy2025 `
  -File C:\src\dockerfiles\build-openrv.ps1 -Src C:\src -BuildDir C:\build -InstallDir C:\out
```

> ✅ **2026-06 検証済み**: 上記で完走し `C:\out\bin\rv.exe`(12.4 MB)+ 完全な install ツリー
> (~1 GB / 約16,000 ファイル)を生成。`dumpbin /dependents rv.exe` の依存はすべて同梱 DLL か
> 標準 Windows システム DLL(+ 同梱 VC ランタイム)で、**開発機固有ライブラリへの依存はゼロ**。

**必須フラグ(検証で確定):**
- **`--cpu-count 6`** — PySide6 は内部 ninja を `os.cpu_count()` 並列で回す。CPU を絞らないと
  QtWebEngineCore の巨大ラッパーを多並列コンパイルしてメモリ枯渇 → `C1060: out of heap space`。
  ホスト 64 GB なら 6 並列(× 約7 GB)が安全。`--memory 48g` も明示する(既定は小さい)。
- **`-e RV_PYSIDE_SKIP_WEBENGINE_CHECK=1`** — `Qt6WebEngineCore.dll` は Media Foundation を要求するが
  servercore に無い。これにより PySide6 の `.pyi` 生成(WebEngine はスタブ化)とパッケージ検証
  (WebEngine import を回避)を通す。**WebEngine バインディング(.pyd)自体はビルドされ、実 Windows
  (Media Foundation あり)では動作する。** 欠けるのは WebEngine の型スタブ(.pyi)のみで実行には不要。
- **`-InstallDir` はバックスラッシュ可**(スクリプトが CMAKE_INSTALL_PREFIX / `--install --prefix` を
  フォワードスラッシュに正規化する。生の `--prefix C:\out` だと install スクリプトが `\o` 等を
  不正エスケープと解釈して失敗するため)。

> ⚠ **GUI/フルな実行検証(実際の再生・ACES2 表示等)はコンテナ不可**(GPU/OpenGL/ディスプレイ無し)。
> コンテナ内では `rv.exe -version` は exit 0 で起動するが GUI サブシステムのため出力は出ない。実 GPU の
> QA 機で行う。バージョン確認のみはホスト(表示あり)で `rv.exe -version` を実行すれば取得できる。
> **v4.0.0 検証済み(2026-07): ホストで `rv.exe -version` → `4.0.0`。成果物 `rv.exe` = 13,124,608 bytes、
> install ツリー 16,471 ファイル。FFmpeg 8(`avcodec-62.dll` 等)+ ProRes デコーダ内蔵、RV 自前の
> OpenSSL 3.x(`libcrypto-3-x64.dll`/`libssl-3-x64.dll`)を同梱。** 実際の再生・ACES2 表示の UAT は
> QA 機で別途実施すること。

- イメージに焼いた `C:\build-openrv.ps1` を使うなら `-File C:\build-openrv.ps1`。
  マウントした最新版を使うなら `-File C:\src\dockerfiles\build-openrv.ps1`(上記)。
- `0xc0370101`(ホスト/コンテナ OS 不一致)が出たら `--isolation=hyperv` を付ける。
- `Permission denied` / `Configuring incomplete` が出たら `:ro` が付いていないか確認。
- `C1060: out of heap space` が出たら `--cpu-count` を下げる(4 など)。
- **完全に手元から独立**させたいなら、ソースをマウントせずコンテナ内で取得:
  `git clone --recursive -b main https://github.com/hiroshisaito/OpenRV-build C:\src`
  してからビルドする(ネットワーク必須・push 済みコミットが対象)。
- ビルドは名前付きボリューム `openrv-build` に残り、再実行時は ExternalProject の
  スタンプでビルド済み依存を再利用する。まっさらからやり直すなら
  `docker volume rm openrv-build`。

### よく使うオプション (build-openrv.ps1)

| オプション | 既定 | 説明 |
|---|---|---|
| `-VfxPlatform CY2025` | env `RV_VFX_PLATFORM` | VFX プラットフォーム |
| `-Generator "..."` | env `CMAKE_GENERATOR` | CMake 生成器 |
| `-BuildType Release` | `Release` | `Release`/`Debug` |
| `-DisableProRes` | off | 既定で本スクリプトは FFmpeg 内蔵 ProRes デコーダを明示有効化(`-DRV_FFMPEG_NON_FREE_DECODERS_TO_ENABLE=prores`。v4.0.0 の upstream 既定は無効)。本オプションで無効化。**商用配布向けに推奨** |
| `-BmdSdkZip <zip>` | env `RV_DEPS_BMD_DECKLINK_SDK_ZIP_PATH` | BlackMagic 出力プラグインを有効化 |
| `-Parallel N` | 論理CPU数 | 並列数 |
| `-ConfigureOnly` | off | configure だけ実行 |
| `-SkipInstall` | off | install を省略 |

> 補足: build-openrv.ps1 は常に `-DRV_FFMPEG=8` を付与し FFmpeg 8 (n8.0) を明示ピンする
> (v4.0.0 の upstream 既定も 8 だが再現性のため固定)。FFmpeg 8 では `RV_FFMPEG_8` ガードにより
> `prores_raw`/`ac3_fixed`/`eac3` が自動無効化され、MSVC C2129 / undefined symbol を回避する。

### BlackMagic DeckLink 出力プラグインを有効化する

SDK zip はイメージに焼き込みません。実行時にバインドマウントで渡します。
ファイル名に `_<major>.<minor>`(例 `Blackmagic_DeckLink_SDK_16.0.zip`)を含めること
(`bmd.cmake` が正規表現で版数を抽出するため)。`midl.exe`(Windows SDK)が
`DeckLinkAPI.h` を生成します。

```powershell
docker run --rm --cpu-count 6 --memory 48g `
  -e RV_PYSIDE_SKIP_WEBENGINE_CHECK=1 `   <# 上記メイン例と同じ必須フラグ #> `
  -e RV_DEPS_BMD_DECKLINK_SDK_ZIP_PATH=C:/bmd/Blackmagic_DeckLink_SDK_16.0.zip `
  -v D:\GitHub\OpenRV-build:C:\src `
  -v openrv-build:C:\build `
  -v D:\rv-install:C:\out `
  -v C:\secrets\bmd:C:\bmd:ro `
  openrv-buildenv:vs2026-cy2025 `
  -File C:\src\dockerfiles\build-openrv.ps1 -Src C:\src -BuildDir C:\build -InstallDir C:\out
```

> AJA プラグインは GitHub から自動取得(MIT, 17.6.0.hotfix1)されるため SDK 不要です。

## 別マシンの Docker へ配布する

このイメージは env-only(本体ソースを含まない)。配布は2通りあるが、**ライセンス上、配れる相手が違う**:

> 🚫 **一般公開（不特定多数への配布・公開レジストリ）は A 一択。**
> ビルド済みイメージ(B)は **VS Build Tools EULA・Windows ベースイメージ・Qt LGPL** により
> **公開配布できない**。B は「VS / Windows ライセンスを持つ相手への私的転送」または
> 「社内/プライベートレジストリ」限定。

| | 中身 | 配布できる範囲 |
|---|---|---|
| **A. リポジトリ配布** | Dockerfile + スクリプト + ソース(バイナリ無し)| **公開可**(OSS リポジトリとして自由)|
| **B. ビルド済みイメージ** | VS Build Tools / Qt / Windows ベース等を内包 | **私的転送 / 社内レジストリ限定**(公開禁止)|

### A. リポジトリを配って各自 `docker build`(公開可・推奨・小さい)

配るもの = この `OpenRV-build` リポジトリ一式(`dockerfiles/`〔Dockerfile + build-openrv.ps1 + 本書〕
+ OpenRV ソース〔Apache-2.0〕+ フォークパッチ、submodule 取得済み)。受け取り側は「ホスト前提条件」を
満たしたうえで `docker build`(~30–40分・要ネット)→ メイン手順で `docker run`。
**各マシンが公式インストーラから VS/Qt/Windows を取得し、各自が EULA に同意してイメージを作る**ので、
配布物にライセンス制限のあるバイナリを含まない=**一般公開でも問題なし**。Git だけで配れるのが利点。

### B. ビルド済みイメージを転送(私的/社内限定・速いが大きい)

```powershell
# 送る側
docker save openrv-buildenv:vs2026-cy2025 -o openrv-buildenv.tar    # 約 23.6GB
# 受け取り側
docker load -i openrv-buildenv.tar
```

加えて **リポジトリ(`build-openrv.ps1` とソース)も別途必要**(イメージは env-only で本体を含まない)。

> ⚠ **B は公開配布できない（再掲・重要）。** イメージには再配布が制限される下記が含まれる:
> - **Visual Studio Build Tools** — EULA が第三者への再配布(を含むイメージ配布)を**禁止**。各利用者が
>   自分でライセンス同意してインストールする前提。**これ1点だけで公開不可。**
> - **Windows ベースイメージ**(servercore:ltsc2022)— 受け取り側に Windows ライセンスが必要。
> - **Qt 6.5.3 (LGPLv3)** — 再配布は可能だが条件付き(ライセンス文同梱・Qt 差し替え可能性の維持 等)。
>
> 許される範囲: **VS / Windows ライセンス保有者への私的転送**、または **社内/プライベートレジストリ**。
> 公開レジストリへの `docker push` は不可。BMD/AJA SDK はそもそも焼いていない。

どちらの方法でも、受け取り側の前提は上の「ホスト前提条件」と同じ(Win11 Pro / Docker Desktop を
Windows コンテナモード / daemon.json `storage-opts`)。ビルド実行は本書メイン手順の `docker run`
(必須フラグ `--cpu-count 6 --memory 48g -e RV_PYSIDE_SKIP_WEBENGINE_CHECK=1`)。

## このイメージが内部で行っている「非永続フィックス」

`workbench_history.md` が記録する、git に存在しない回避策をイメージ/ヘルパーが
エンコードしています:

- `RUSTUP_TOOLCHAIN=stable-x86_64-pc-windows-msvc`(既定 `-gnu` だと cryptography リンク失敗)
- `CMAKE_POLICY_VERSION_MINIMUM=3.5`(**ENV で**。`-D` だと Qt config を壊す)
- `VIRTUAL_ENV` クリア(PySide6 の MAX_PATH 超過 → C1083 回避)
- 短い `TMP/TEMP/TMPDIR=C:\_rvtmp`(opentimelineio の pip tlog MAX_PATH 回避)
- **CPython を v143/MSVC 14.44 でビルド**(VS2026 既定の v180 は CPython の PCbuild が解決できず
  `MSB8020`)。`$env:PlatformToolset` は**あえて設定しない**(CMake 側の既定 v180 と競合するため)。
  代わりに build-openrv.ps1 が dependencies ビルドの失敗時に `python.props` へ
  `<PlatformToolset>v143</PlatformToolset>` を注入して resume する **= これが実際に効く主機構**
  (フレッシュビルドでは「初回失敗 → 注入 → 再試行で成功」となる)。CMake 依存側は v180 + MSVC 14.50
  ピン(`$env:VCToolsVersion=14.50`、14.51 を一時無効化)。
- `-DGIT_EXECUTABLE=...Git/bin/git.exe`(MSYS2 git は ExternalProject clone を壊す)
- ビルド前に `Enter-VsDevShell`(FFmpeg/dav1d/GLEW が `cl.exe` を PATH から呼ぶため)

## 検証済みの要点 (2026-06、コンテナで実ビルド + まっさら再現を確認)

空ボリュームから全28依存をビルドして完走し、`rv.exe`(13,009,408 bytes)+ 完全な install ツリーを生成。
別ボリュームでのまっさら再ビルドでも **同一サイズの rv.exe** を確認(再現性 OK)。当初の懸念点はすべて解決済み:

1. **VS2026 (VS18) Build Tools のコンテナ導入** — OK。`aka.ms/vs/18/stable/vs_buildtools.exe`
   + `Workload.VCTools` + `Windows11SDK.22621` + `VC.14.50.18.0` / `VC.14.44.17.14` が通る。
2. **CPython のツールセット** — `$env:PlatformToolset` は使わず(CMake 既定 v180 と競合)、
   `python.props` への v143 注入(dependencies 失敗時リトライ)で解決。上記「非永続フィックス」参照。
3. **MSYS2 残留プロセス kill**(`taskkill /F /FI "MODULES eq msys-2.0.dll"`)— OK(flex/bison 導入を検証)。
4. **MAX_PATH ×3**(短ルート + `VIRTUAL_ENV` クリア + 短 TMP `C:\_rvtmp`)— OK。
5. **C1060 / Media Foundation / install パス** — `--cpu-count 6 --memory 48g`(PySide6 の WebEngine
   ラッパー多並列コンパイルによる C1060 回避)、`-e RV_PYSIDE_SKIP_WEBENGINE_CHECK=1`(MF 非搭載の
   servercore で WebEngine の .pyi をスタブ化 + パッケージ検証を回避)、install prefix のフォワード
   スラッシュ正規化、で解決(本書のメイン手順に反映済み)。

> ⚠ **唯一残る外部依存リスク = インストーラ URL の生存**(`aka.ms/vs`、MSYS2 nightly sfx、
> `win.rustup.rs`、Qt ミラー)。長期の再現性を重視するなら、これらの取得物をローカルミラーに pin する。

詳細な経緯は `workbench_history.md` と `FORK_NOTES.md` を参照。
