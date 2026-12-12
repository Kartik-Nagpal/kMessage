<#
Builds kMessage and installs it on this Windows PC and on every plugged-in
Android phone (USB debugging on), then (re)starts it everywhere.

  .\install.ps1               desktop + all phones
  .\install.ps1 -Desktop      desktop only
  .\install.ps1 -Phones       phones only
  .\install.ps1 -Release      release APK instead of debug (release key if set up, see docs/development.md)
  .\install.ps1 -NoLaunch     install without (re)starting the app
  .\install.ps1 -Variant NAME  which UI to build (default: classic; see docs/adding-a-ui.md)

If scripts are blocked: powershell -ExecutionPolicy Bypass -File .\install.ps1
Needs Flutter on PATH; adb from PATH or the Android SDK (ANDROID_HOME, or
%LOCALAPPDATA%\Android\Sdk). See docs/development.md for the Go core (kcore.dll).
#>
param([switch]$Desktop, [switch]$Phones, [switch]$Release, [switch]$NoLaunch, [string]$Variant = 'classic')
# Each UI variant has its own entry point (app/lib/main_<variant>.dart).
# The version and build number from pubspec.yaml go into the app: the
# updater compares them with what a release offers.
$versionLine = ((Select-String -Path (Join-Path $PSScriptRoot 'app\pubspec.yaml') -Pattern '^version:\s*(\S+)').Matches[0].Groups[1].Value)
$appVersion, $appBuild = $versionLine -split '\+', 2
$target = @('-t', "lib/main_$Variant.dart", "--dart-define=KM_VARIANT=$Variant",
    "--dart-define=KM_VERSION=$appVersion", "--dart-define=KM_BUILD=$appBuild")
$ErrorActionPreference = 'Stop'

$doDesktop = -not $Phones -or $Desktop
$doPhones = -not $Desktop -or $Phones
$apkMode = if ($Release) { 'release' } else { 'debug' }
$app = Join-Path $PSScriptRoot 'app'

function Say($m) { Write-Host "`n==> $m" -ForegroundColor Cyan }
function Warn($m) { Write-Host $m -ForegroundColor Yellow }
function Run { & $args[0] $args[1..($args.Count - 1)]; if ($LASTEXITCODE) { throw "$($args -join ' ') failed ($LASTEXITCODE)" } }

if (-not (Get-Command flutter -ErrorAction SilentlyContinue)) { throw 'flutter not found on PATH' }

# --- phones: who's plugged in ---------------------------------------------------
$adb = $null
$serials = @()
if ($doPhones) {
  $candidates = @((Get-Command adb -ErrorAction SilentlyContinue).Source)
  foreach ($sdk in @($env:ANDROID_HOME, $env:ANDROID_SDK_ROOT, "$env:LOCALAPPDATA\Android\Sdk")) {
    if ($sdk) { $candidates += Join-Path $sdk 'platform-tools\adb.exe' }
  }
  $adb = $candidates | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
  if (-not $adb) { Warn 'adb not found: skipping phones'; $doPhones = $false }
}
if ($doPhones) {
  & $adb start-server *> $null
  foreach ($line in (& $adb devices | Select-Object -Skip 1)) {
    $serial, $state = -split $line
    switch ($state) {
      'device' { $serials += $serial }
      'unauthorized' { Warn "phone ${serial}: unlock it and tap Allow on the USB debugging prompt, then re-run" }
      'offline' { Warn "phone $serial is offline: replug it" }
    }
  }
  if (-not $serials) { Warn 'no authorized phones plugged in'; $doPhones = $false }
}

# --- desktop: the Go core (kcore.dll) ------------------------------------------
# The repo carries a cross-compiled core/bin/kcore.dll (core/build-windows-dll.sh
# on Linux), which the CMake build uses as-is. Without it, CMake compiles the
# core itself, which needs Go and a MinGW-w64 gcc on PATH.
if ($doDesktop) {
  $dll = Join-Path $PSScriptRoot 'core\bin\kcore.dll'
  if (Test-Path $dll) {
    if (Get-Command git -ErrorAction SilentlyContinue) {
      $dllTime = git -C $PSScriptRoot log -1 --format=%ct -- core/bin/kcore.dll
      $srcTime = git -C $PSScriptRoot log -1 --format=%ct -- core ':(exclude)core/bin'
      $srcDirty = git -C $PSScriptRoot status --porcelain -- core ':(exclude)core/bin'
      if (($dllTime -and $srcTime -and [long]$srcTime -gt [long]$dllTime) -or $srcDirty) {
        Warn 'core/bin/kcore.dll is older than the Go code in core/: run core/build-windows-dll.sh on Linux and commit the DLL (building with the old one)'
      }
    }
  } else {
    $missing = @('go', 'gcc') | Where-Object { -not (Get-Command $_ -ErrorAction SilentlyContinue) }
    if ($missing) {
      throw ("core\bin\kcore.dll is missing and $($missing -join ' and ') isn't on PATH to build it. " +
        'Pull the repo (it carries the DLL), copy it from a Linux build (core/build-windows-dll.sh), ' +
        'or install Go and MinGW-w64 gcc (MSYS2: pacman -S mingw-w64-ucrt-x86_64-gcc).')
    }
    Say 'No prebuilt kcore.dll: the build compiles the Go core'
  }
}

Push-Location $app
try {
  # --- desktop ---------------------------------------------------------------
  if ($doDesktop) {
    Say 'Building the Windows app'
    # The build replaces kmessage.exe and its DLLs, so stop a running copy first.
    $running = Get-Process kmessage -ErrorAction SilentlyContinue
    if ($running) { $running | Stop-Process -Force; $running | Wait-Process -Timeout 10 -ErrorAction SilentlyContinue }
    Run flutter build windows --release @target
    if (-not $NoLaunch) {
      Say ($(if ($running) { 'Restarting kMessage' } else { 'Starting kMessage' }))
      Start-Process (Join-Path $app 'build\windows\x64\runner\Release\kmessage.exe')
    }
  }

  # --- phones ----------------------------------------------------------------
  if ($doPhones) {
    Say "Building the Android app ($apkMode)"
    # 64-bit ARM only (see abiFilters in android/app/build.gradle.kts).
    Run flutter build apk "--$apkMode" --target-platform android-arm64 @target
    $apk = Join-Path $app "build\app\outputs\flutter-apk\app-$apkMode.apk"
    $pkg = (Select-String -Path 'android\app\build.gradle.kts' -Pattern 'applicationId\s*=\s*"(.+)"').Matches[0].Groups[1].Value
    foreach ($s in $serials) {
      $model = (& $adb -s $s shell getprop ro.product.model).Trim()
      Say "Installing on $model ($s)"
      # --user 0: Samsung's Secure Folder is a second Android user adb can't install into.
      & $adb -s $s install -r --user 0 $apk
      if ($LASTEXITCODE) { Warn "install failed on $s (a differently-signed copy installed? uninstall it first. Or not a 64-bit ARM phone)"; continue }
      if (-not $NoLaunch) { & $adb -s $s shell monkey -p $pkg -c android.intent.category.LAUNCHER 1 *> $null }
    }
  }
} finally {
  Pop-Location
}

Say 'Done'
