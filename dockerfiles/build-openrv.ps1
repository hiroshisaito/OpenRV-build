<#
.SYNOPSIS
  OpenRV (hiroshisaito/OpenRV-build) を Windows コンテナ内でビルドするヘルパー。
  Dockerfile.Windows11-CY2025 が C:\build-openrv.ps1 として COPY する。

.DESCRIPTION
  検証済み構成 (この repo の _build/CMakeCache.txt 実測):
    生成器 "Visual Studio 18 2026" / CMake 4.2.3 / -A x64 / -T 無指定 / CY2025
  本スクリプトが行う「非永続フィックス」(git に無く、イメージ ENV だけでは
  足りないもの):
    * VsDevShell に入る (FFmpeg/dav1d/GLEW は cl.exe を PATH から直接呼ぶため。
      Boost は専用ラッパーが自前で環境を整えるので VS 環境継承でも問題なし)。
    * VIRTUAL_ENV をクリア (残留すると PySide6 のビルドディレクトリ名が伸び
      MAX_PATH 超過 → C1083)。
    * 短い TMP/TEMP/TMPDIR (opentimelineio の pip tlog が MAX_PATH 超過するのを防ぐ。
      python3.cmake も pip 用に短 temp を設定するが多重防御)。
    * MSBuild プロパティ PlatformToolset=v143 を環境変数で立てる。CPython の
      PCbuild/python.props は PlatformToolset 未指定時 VisualStudioVersion 18.0 で
      v140 にフォールバックして失敗するが、環境変数で非空にすれば v143 を維持できる
      (python.props を編集せず解決)。効かない環境向けに python.props 直接パッチも
      フォールバックとして実装。
    * -DGIT_EXECUTABLE で Git for Windows を固定 (MSYS2 git は ExternalProject の
      clone を 'remote helper https aborted session' で壊す)。

.NOTES
  ⚠ ProRes: 本フォークは FFmpeg 内蔵 ProRes デコーダを既定有効化している
    (Apple 非ライセンス)。商用配布物には -DisableProRes を推奨。
  ⚠ BMD/AJA SDK はイメージに焼かない。BMD は -BmdSdkZip / 環境変数で実行時に渡す。
#>
[CmdletBinding()]
param(
  [string]$VfxPlatform = $(if ($env:RV_VFX_PLATFORM) { $env:RV_VFX_PLATFORM } else { 'CY2025' }),
  [string]$Generator   = $(if ($env:CMAKE_GENERATOR) { $env:CMAKE_GENERATOR } else { 'Visual Studio 18 2026' }),
  [string]$BuildType   = 'Release',
  [string]$QtLocation  = 'C:/Qt/6.5.3/msvc2019_64',
  [string]$PerlRoot    = 'C:/Strawberry/perl/bin',
  [string]$Src         = 'C:\rv',
  [string]$BuildDir    = 'C:\rv\_build',
  [string]$InstallDir  = 'C:\rv\_install',
  [string]$BmdSdkZip   = $env:RV_DEPS_BMD_DECKLINK_SDK_ZIP_PATH,
  [int]$Parallel       = 0,
  [switch]$DisableProRes,
  [switch]$ConfigureOnly,
  [switch]$SkipInstall
)

# 'Continue' は意図的。'Stop' だと PowerShell 5.1 が cmake/bison/flex の stderr 警告を
# 致命的エラーと誤認して configure/build を途中で打ち切る(native コマンドの既知の罠)。
# 実際の失敗は Invoke-Checked の $LASTEXITCODE と明示的な Die() で検出する。
$ErrorActionPreference = 'Continue'

function Step($msg)  { Write-Host "==> $msg" -ForegroundColor Cyan }
function Warn($msg)  { Write-Host "WARN: $msg" -ForegroundColor Yellow }
function Die($msg)   { Write-Host "ERROR: $msg" -ForegroundColor Red; exit 1 }

function Invoke-Checked {
  param([Parameter(Mandatory)][string]$Exe, [Parameter(Mandatory)][string[]]$Args)
  Write-Host ">> $Exe $($Args -join ' ')" -ForegroundColor DarkGray
  # cmake/bison/flex は警告を stderr に出す。stderr のまま外へ流すと、コンテナ→docker→
  # 外側シェルへ伝播し native コマンドエラー扱いで打ち切られることがある。stderr を
  # stdout にマージし、Write-Host で「ただのテキスト」として出す($LASTEXITCODE は保持)。
  & $Exe @Args 2>&1 | ForEach-Object { Write-Host $_ }
  return $LASTEXITCODE
}

# ---------------------------------------------------------------------------
# 0) MSVC 開発環境に入る (Enter-VsDevShell)。これがないと FFmpeg/dav1d/GLEW が
#    cl.exe を見つけられない。VS Build Tools にも DevShell モジュールは入る。
# ---------------------------------------------------------------------------
Step "Visual Studio 開発環境に入る (Enter-VsDevShell)"
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
if (-not (Test-Path $vswhere)) { Die "vswhere が見つからない: $vswhere (VS Build Tools 未導入?)" }
$vsPath = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (-not $vsPath) { Die "VC.Tools を持つ VS インストールが見つからない" }

# --- MSVC 14.50 を強制 (VsDevShell の前に) ---------------------------------
# コンテナ既定の MSVC 14.51 は Qt 6.5.3 のヘッダが使う stdext を削除しており非互換
# (imgui/PySide6 等が C2065/C3861 で失敗)。実機の成功ビルドは 14.50。
# 14.51 を無効化して 14.50 を唯一の選択肢にする。3経路すべてを塞ぐ必要がある:
#  (1) MSBuild(CMake生成)= props Choose が 14.51 優先 → VC.14.51.props をリネーム
#  (2) make_pyside6.py = VC\Tools\MSVC\* を降順 listdir して cl.exe のある最上位を採用
#      → 14.51 ディレクトリを MSVC\ の外へ移動(同一場所リネームでは cl.exe が残り拾われる)
#  (3) vcvarsall の既定 = Microsoft.VCToolsVersion.default.txt を 14.50 に
$msvcRoot = Join-Path $vsPath 'VC\Tools\MSVC'
$msvcParent = Split-Path $msvcRoot -Parent
$v1450 = (Get-ChildItem $msvcRoot -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '14.50.*' } | Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1).Name
if ($v1450) {
  # @() で先に列挙を確定させる。14.51 を MSVC\ の外(VC\Tools\)へ移動して listdir から消す。
  @(Get-ChildItem $msvcRoot -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '14.51.*' }) | ForEach-Object {
    Move-Item -LiteralPath $_.FullName -Destination (Join-Path $msvcParent ($_.Name + '.disabled')) -ErrorAction SilentlyContinue
  }
  $props1451 = Join-Path $vsPath 'VC\Auxiliary\Build\v145\Microsoft.VCToolsVersion.VC.14.51.props'
  if (Test-Path $props1451) { Rename-Item -LiteralPath $props1451 -NewName 'Microsoft.VCToolsVersion.VC.14.51.props.disabled' -ErrorAction SilentlyContinue }
  Set-Content -LiteralPath (Join-Path $vsPath 'VC\Auxiliary\Build\Microsoft.VCToolsVersion.default.txt') -Value $v1450 -Encoding ascii
  Write-Host "MSVC 14.51 を無効化し 14.50 ($v1450) を強制" -ForegroundColor Green
} else {
  Warn "MSVC 14.50 が見つからない。既定(14.51)を使用 — Qt 6.5.3 stdext エラーの可能性大。"
}

$devShellDll = Join-Path $vsPath 'Common7\Tools\Microsoft.VisualStudio.DevShell.dll'
if (-not (Test-Path $devShellDll)) { Die "DevShell モジュールが見つからない: $devShellDll" }
Import-Module $devShellDll
Enter-VsDevShell -VsInstallPath $vsPath -SkipAutomaticLocation -DevCmdArguments '-arch=amd64 -host_arch=amd64' | Out-Null
Write-Host "VS: $vsPath" -ForegroundColor Green

# ---------------------------------------------------------------------------
# 1) 非永続フィックス (環境変数)
# ---------------------------------------------------------------------------
Step "環境を整える (非永続フィックス)"
Remove-Item Env:\VIRTUAL_ENV -ErrorAction SilentlyContinue

$tmp = 'C:\_rvtmp'
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
$env:TMP = $tmp; $env:TEMP = $tmp; $env:TMPDIR = $tmp

# Qt の bin を PATH に追加。PySide6 の .pyi(型スタブ)生成は、ビルド済みモジュールを
# import して走るため、QtWebEngineCore 等の依存 DLL(Qt6WebEngineCore.dll など)が
# 必要。make_pyside6.py は PATH を掃除するが C:\ 形式の有効エントリは保持するので、
# ここで Qt bin を前置すれば build_env に伝播する。
$qtBin = ($QtLocation -replace '/', '\') + '\bin'
if (Test-Path $qtBin) { $env:PATH = "$qtBin;" + $env:PATH; Write-Host "Qt bin を PATH に追加: $qtBin" }

# ツールセット方針:
#  - CMake 生成プロジェクト(imgui/OpenEXR 等): CMake が既定で v180 を書く + 14.50(14.51無効化済み)。
#  - CPython の PCbuild: v180 は CPython の import 順序(python.props を Cpp.Default.props より
#    先に読む)と噛み合わず _ToolsetFound=false で MSB8020 になる。実機と同じく **v143**
#    (= VS2022 ツールセット + MSVC 14.44)を python.props パッチで使わせる(下の dependencies
#    リカバリで注入)。そのため $env:PlatformToolset はあえて設定しない(設定すると CPython の
#    python.props v143 と競合し得る。CMake 側は既定 v180 で問題ない)。

# MSVC バージョンピン留め: VS2026 既定は最新の 14.51 だが、Qt 6.5.3 のヘッダが使う
# stdext を 14.51 が削除しており非互換(imgui 等のコンパイルが C2065 で失敗)。
# 実機で成功したのは 14.50。イメージに入れた 14.50.x を発見し、CMake 生成プロジェクト
# (-T v180,version=14.50.x)と CPython の MSBuild(VCToolsVersion env)の双方に使わせる。
$script:MsvcToolsetArg = ''
$msvcRoot = Join-Path $vsPath 'VC\Tools\MSVC'
$v1450 = (Get-ChildItem $msvcRoot -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '14.50.*' } | Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1).Name
if ($v1450) {
  $env:VCToolsVersion = $v1450
  $script:MsvcToolsetArg = "v180,version=$v1450"
  Write-Host "MSVC pinned to $v1450 (Qt 6.5.3 と非互換の 14.51 を回避)" -ForegroundColor Green
} else {
  Warn "MSVC 14.50 が見つからない。既定(14.51)を使用 — Qt 6.5.3 stdext エラーの可能性大。"
}

# (RUSTUP_TOOLCHAIN / CMAKE_POLICY_VERSION_MINIMUM / DISTUTILS_USE_SDK /
#  PATH はイメージの ENV で設定済み)
Write-Host "RUSTUP_TOOLCHAIN          = $env:RUSTUP_TOOLCHAIN"
Write-Host "CMAKE_POLICY_VERSION_MIN. = $env:CMAKE_POLICY_VERSION_MINIMUM"
Write-Host "CPython toolset           = v143 (python.props 注入)"
Write-Host "TMP                       = $env:TMP"

# ---------------------------------------------------------------------------
# 2) 事前チェック
# ---------------------------------------------------------------------------
Step "事前チェック"
if (-not (Test-Path "$Src\CMakeLists.txt")) { Die "ソースが $Src に見つからない。-v `${PWD}:C:\rv でマウントしたか確認。" }
if (-not (Test-Path $QtLocation))           { Die "Qt が見つからない: $QtLocation" }
if (-not (Test-Path $PerlRoot))             { Die "Strawberry Perl が見つからない: $PerlRoot (OpenSSL ビルドに必須)" }
$gitExe = 'C:/Program Files/Git/bin/git.exe'
if (-not (Test-Path $gitExe))               { Die "Git for Windows が見つからない: $gitExe" }
# マウントしたソースはコンテナと別ユーザ所有なので Git の dubious ownership を解除
# (rv_git.cmake が configure 時に git を呼ぶため。submodule も含め全ディレクトリを許可)
& $gitExe config --global --add safe.directory '*' 2>$null
& $gitExe config --global --add safe.directory "$Src" 2>$null
if ($Parallel -le 0) { $Parallel = [Environment]::ProcessorCount }
Write-Host "Parallel jobs = $Parallel"

# ブランチ確認 (main 推奨 — VS2025/CY2025 パッチを全内包)
try {
  $branch = & $gitExe -C $Src rev-parse --abbrev-ref HEAD 2>$null
  if ($branch -and $branch -ne 'main') { Warn "現在のブランチは '$branch'。VS2025/CY2025 パッチを含むのは 'main'(または local-vs2025-patches の子孫)。" }
} catch { }

# ホスト Python の補助パッケージ (pyyaml/requests/py7zr 等)。一部の依存展開で使用。
if (Test-Path "$Src\requirements.txt") {
  Step "ホスト Python 補助パッケージを導入 (requirements.txt)"
  & C:\Python311\python.exe -m pip install --upgrade -r "$Src\requirements.txt"
}

# ---------------------------------------------------------------------------
# 3) configure
# ---------------------------------------------------------------------------
Step "CMake configure"
$cfg = @(
  '-B', $BuildDir, '-S', $Src,
  '-G', $Generator, '-A', 'x64',
  "-DCMAKE_BUILD_TYPE=$BuildType",
  "-DRV_VFX_PLATFORM=$VfxPlatform",
  "-DCMAKE_INSTALL_PREFIX=$InstallDir",
  "-DRV_DEPS_QT_LOCATION=$QtLocation",
  "-DRV_DEPS_WIN_PERL_ROOT=$PerlRoot",
  # MSYS2 git ではなくネイティブ git を強制 (ExternalProject clone のため)
  "-DGIT_EXECUTABLE=$gitExe"
)
# MSVC 14.50 のピン留めは $env:VCToolsVersion(上で設定)で行う。
# 注意: cmake に -T v180,version=14.50.x を渡すと configure プローブが MSB8020 で失敗するため -T は使わない。
# CMake 生成の .vcxproj は VCToolsVersion を明示しないので、env の VCToolsVersion=14.50 が
# MSBuild プロパティとして採用され、コンパイラが 14.50 になる(toolset は既定 v180)。
if ($DisableProRes) {
  # 商用配布向け: FFmpeg 内蔵 ProRes デコーダ(Apple 非ライセンス)を無効化
  $cfg += '-DRV_FFMPEG_NON_FREE_DECODERS_TO_ENABLE='
}
if ($BmdSdkZip -and (Test-Path $BmdSdkZip)) {
  Write-Host "BMD DeckLink SDK: $BmdSdkZip (BlackMagic 出力プラグインを有効化)" -ForegroundColor Green
  $cfg += "-DRV_DEPS_BMD_DECKLINK_SDK_ZIP_PATH=$BmdSdkZip"
} else {
  Warn "BMD SDK zip 未指定 — BlackMagic 出力プラグインは無効(AJA は GitHub から自動取得)。"
}
if ((Invoke-Checked -Exe 'cmake' -Args $cfg) -ne 0) { Die "configure 失敗" }

if ($ConfigureOnly) { Step "ConfigureOnly 指定のため終了"; exit 0 }

# ---------------------------------------------------------------------------
# 4) dependencies — python.props v143 リカバリ付き
#    PlatformToolset=v143 環境変数で通常は回避できるが、効かない場合に備え、
#    失敗時 python.props を直接パッチして resume (ExternalProject はスタンプで再開)。
# ---------------------------------------------------------------------------
$pp = Join-Path $BuildDir 'RV_DEPS_PYTHON3\src\PCbuild\python.props'

function Patch-PythonProps([string]$path) {
  $content = (Get-Content -Raw -LiteralPath $path).TrimEnd()
  if ($content -match "VisualStudioVersion[^<]*18\.0") { return $false } # 既にパッチ済み
  $inject = @'
  <PropertyGroup Condition="'$(VisualStudioVersion)' == '18.0'">
    <PlatformToolset>v143</PlatformToolset>
  </PropertyGroup>
</Project>
'@
  $marker = '</Project>'
  $idx = $content.LastIndexOf($marker)
  if ($idx -lt 0) { return $false }
  $content = $content.Substring(0, $idx).TrimEnd() + "`r`n" + $inject + "`r`n"
  Set-Content -LiteralPath $path -Value $content -Encoding UTF8
  return $true
}

Step "dependencies をビルド (サードパーティ28本)"
$built = $false
for ($attempt = 1; $attempt -le 2; $attempt++) {
  $rc = Invoke-Checked -Exe 'cmake' -Args @('--build', $BuildDir, '--config', $BuildType, '--parallel', "$Parallel", '--target', 'dependencies')
  if ($rc -eq 0) { $built = $true; break }
  # 失敗 — python.props が未パッチなら適用して resume (検証済み手動フローと同等)
  if ((Test-Path $pp) -and (Patch-PythonProps $pp)) {
    Warn "dependencies ビルド失敗。python.props に VS18→v143 を注入して再試行 (試行 $attempt)。"
    continue
  }
  Die "dependencies ビルド失敗 (exit $rc)。python.props リカバリ適用不可。ログを確認。"
}
if (-not $built) { Die "dependencies ビルドがリトライ後も失敗。" }

# ---------------------------------------------------------------------------
# 5) main_executable (本体 + lib + plugin + package。推移的に全部ビルド)
# ---------------------------------------------------------------------------
Step "main_executable をビルド"
if ((Invoke-Checked -Exe 'cmake' -Args @('--build', $BuildDir, '--config', $BuildType, '--parallel', "$Parallel", '--target', 'main_executable')) -ne 0) {
  Die "main_executable ビルド失敗"
}

# ---------------------------------------------------------------------------
# 6) install
# ---------------------------------------------------------------------------
if (-not $SkipInstall) {
  Step "インストールツリーを作成 ($InstallDir)"
  if ((Invoke-Checked -Exe 'cmake' -Args @('--install', $BuildDir, '--config', $BuildType, '--prefix', $InstallDir)) -ne 0) {
    Die "install 失敗"
  }
}

Step "完了"
$rv = Join-Path $InstallDir 'bin\rv.exe'
if (Test-Path $rv) {
  Write-Host "rv.exe: $rv" -ForegroundColor Green
  & $rv -version
} else {
  Write-Host "ステージ成果物: $BuildDir\stage\app\bin" -ForegroundColor Green
}
