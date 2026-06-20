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
| VFX プラットフォーム | CY2025 (Qt 6.5.3 / Python 3.11.9 / OCIO 2.4.2 / Boost 1.85.0) |
| ベースイメージ | `mcr.microsoft.com/windows/servercore:ltsc2022` |
| ソースブランチ | `main`(VS2025/CY2025 パッチを全内包) |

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
   既定の 20GB では VS Build Tools が入りません(イメージは実測 25〜40GB)。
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

> ⚠ **`rv.exe -version`/GUI の実行検証はコンテナでは不可**(GPU/OpenGL/ディスプレイ無し)。
> コンテナの成果物は install ツリー。実行検証は実 GPU の QA 機で `rv.exe -version`(→ 3.1.0)等で行う。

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
| `-DisableProRes` | off | FFmpeg 内蔵 ProRes(Apple 非ライセンス)を無効化。**商用配布向けに推奨** |
| `-BmdSdkZip <zip>` | env `RV_DEPS_BMD_DECKLINK_SDK_ZIP_PATH` | BlackMagic 出力プラグインを有効化 |
| `-Parallel N` | 論理CPU数 | 並列数 |
| `-ConfigureOnly` | off | configure だけ実行 |
| `-SkipInstall` | off | install を省略 |

### BlackMagic DeckLink 出力プラグインを有効化する

SDK zip はイメージに焼き込みません。実行時にバインドマウントで渡します。
ファイル名に `_<major>.<minor>`(例 `Blackmagic_DeckLink_SDK_16.0.zip`)を含めること
(`bmd.cmake` が正規表現で版数を抽出するため)。`midl.exe`(Windows SDK)が
`DeckLinkAPI.h` を生成します。

```powershell
docker run --rm -it --isolation=process `
  -v D:\GitHub\OpenRV-build:C:\src `
  -v openrv-build:C:\build `
  -v D:\rv-install:C:\out `
  -v C:\secrets\bmd:C:\bmd:ro `
  -e RV_DEPS_BMD_DECKLINK_SDK_ZIP_PATH=C:/bmd/Blackmagic_DeckLink_SDK_16.0.zip `
  openrv-buildenv:vs2026-cy2025 `
  -File C:\src\dockerfiles\build-openrv.ps1 -Src C:\src -BuildDir C:\build -InstallDir C:\out
```

> AJA プラグインは GitHub から自動取得(MIT, 17.6.0.hotfix1)されるため SDK 不要です。

## このイメージが内部で行っている「非永続フィックス」

`workbench_history.md` が記録する、git に存在しない回避策をイメージ/ヘルパーが
エンコードしています:

- `RUSTUP_TOOLCHAIN=stable-x86_64-pc-windows-msvc`(既定 `-gnu` だと cryptography リンク失敗)
- `CMAKE_POLICY_VERSION_MINIMUM=3.5`(**ENV で**。`-D` だと Qt config を壊す)
- `VIRTUAL_ENV` クリア(PySide6 の MAX_PATH 超過 → C1083 回避)
- 短い `TMP/TEMP/TMPDIR=C:\_rvtmp`(opentimelineio の pip tlog MAX_PATH 回避)
- `PlatformToolset=v143`(CPython PCbuild が VS18 で v140 にフォールバックするのを防ぐ。
  効かない場合は `python.props` を直接パッチして resume するフォールバック付き)
- `-DGIT_EXECUTABLE=...Git/bin/git.exe`(MSYS2 git は ExternalProject clone を壊す)
- ビルド前に `Enter-VsDevShell`(FFmpeg/dav1d/GLEW が `cl.exe` を PATH から呼ぶため)

## 初回ビルドで検証すべき項目 (机上設計のため未実証)

1. **VS2026 (VS18) Build Tools のコンテナ導入** — `aka.ms/vs/18/stable/vs_buildtools.exe`
   + `Microsoft.VisualStudio.Workload.VCTools` が通るか(GA 後数ヶ月で VS2022 ほど
   枯れていない)。`Windows11SDK.22621` コンポーネント ID が当該チャネルに存在するか。
2. **`PlatformToolset=v143` 環境変数**が CPython PCbuild に効くか(効かなければ
   `python.props` 直接パッチのフォールバックが発動)。本質的な恒久対策は
   `make_python.py` の `build.bat` 呼び出しに `/p:PlatformToolset=v143` を渡すこと。
3. **MSYS2 残留プロセス kill**(`taskkill /F /FI "MODULES eq msys-2.0.dll"`)が効くか。
4. **MAX_PATH ×3** が全て回避できるか(短ルート + `VIRTUAL_ENV` クリア + 短 TMP)。
5. **インストーラ URL の生存**(`aka.ms/vs`、MSYS2 nightly sfx、`win.rustup.rs`、
   Qt ミラー)。再現性重視なら依存 tarball をローカルミラーに pin。

問題が出たら `workbench_history.md`(セッション 2/5)と `FORK_NOTES.md` を参照。
