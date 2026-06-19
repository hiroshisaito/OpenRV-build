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

$ErrorActionPreference = 'Stop'

function Step($msg)  { Write-Host "==> $msg" -ForegroundColor Cyan }
function Warn($msg)  { Write-Host "WARN: $msg" -ForegroundColor Yellow }
function Die($msg)   { Write-Host "ERROR: $msg" -ForegroundColor Red; exit 1 }

function Invoke-Checked {
  param([Parameter(Mandatory)][string]$Exe, [Parameter(Mandatory)][string[]]$Args)
  Write-Host ">> $Exe $($Args -join ' ')" -ForegroundColor DarkGray
  & $Exe @Args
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

# CPython PCbuild が VisualStudioVersion 18.0 で v140 にフォールバックするのを防ぐ。
# CMake 生成の .vcxproj は明示的に PlatformToolset を書くので影響を受けない。
$env:PlatformToolset = 'v143'

# (RUSTUP_TOOLCHAIN / CMAKE_POLICY_VERSION_MINIMUM / DISTUTILS_USE_SDK /
#  PATH はイメージの ENV で設定済み)
Write-Host "RUSTUP_TOOLCHAIN          = $env:RUSTUP_TOOLCHAIN"
Write-Host "CMAKE_POLICY_VERSION_MIN. = $env:CMAKE_POLICY_VERSION_MINIMUM"
Write-Host "PlatformToolset           = $env:PlatformToolset"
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
