# Installs kMessage from this release folder for the current user (no admin).
#
#   powershell -ExecutionPolicy Bypass -File install.ps1              install or update
#   powershell -ExecutionPolicy Bypass -File install.ps1 -Uninstall   remove the app (keeps your pairing and messages)
#
# The app goes to %LOCALAPPDATA%\Programs\kMessage with a Start-menu
# shortcut. Your data stays in %APPDATA%\kmessage, untouched by both install
# and uninstall. Once installed this way, kMessage updates itself.
param([switch]$Uninstall)
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$dest = Join-Path $env:LOCALAPPDATA 'Programs\kMessage'
$shortcut = Join-Path ([Environment]::GetFolderPath('Programs')) 'kMessage.lnk'

function Stop-KMessage {
    Get-Process -Name kmessage -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "$dest*" } | ForEach-Object {
        $_.CloseMainWindow() | Out-Null
        if (-not $_.WaitForExit(5000)) { $_ | Stop-Process -Force }
    }
}

if ($Uninstall) {
    Stop-KMessage
    if (Test-Path $dest) { Remove-Item -Recurse -Force $dest }
    if (Test-Path $shortcut) { Remove-Item -Force $shortcut }
    Write-Host 'kMessage removed. Your pairing and messages are still in %APPDATA%\kmessage (delete that folder to forget them).'
    exit 0
}

if (-not (Test-Path (Join-Path $here 'kmessage.exe'))) {
    Write-Error 'Run this from the extracted kMessage folder (the one with kmessage.exe in it).'
    exit 1
}

# Copy beside the old install, then swap, so a failed copy leaves it intact.
Stop-KMessage
$fresh = "$dest.new"
$old = "$dest.old"
if (Test-Path $fresh) { Remove-Item -Recurse -Force $fresh }
New-Item -ItemType Directory -Force -Path $fresh | Out-Null
Copy-Item -Recurse -Force (Join-Path $here '*') $fresh
Remove-Item -Force (Join-Path $fresh 'install.ps1') -ErrorAction SilentlyContinue
if (Test-Path $old) { Remove-Item -Recurse -Force $old }
if (Test-Path $dest) { Rename-Item $dest $old }
Rename-Item $fresh $dest
if (Test-Path $old) { Remove-Item -Recurse -Force $old }

$shell = New-Object -ComObject WScript.Shell
$link = $shell.CreateShortcut($shortcut)
$link.TargetPath = Join-Path $dest 'kmessage.exe'
$link.WorkingDirectory = $dest
$link.Description = 'kMessage'
$link.Save()

Write-Host "kMessage is installed in $dest and in the Start menu."
Write-Host 'It will keep itself up to date from now on (Settings, Updates).'
