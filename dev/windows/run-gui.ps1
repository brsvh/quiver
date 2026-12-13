# SPDX-License-Identifier: GPL-3.0-or-later
param(
    [Parameter(Mandatory=$true)][string]$OutputDirectory,
    [string]$EmacsExe,
    [ValidateSet(100,125,150)][int]$ScalePercent = 100,
    [switch]$ConfigureDpi
)
$ErrorActionPreference = 'Stop'
$OutputDirectory = [IO.Path]::GetFullPath($OutputDirectory)
New-Item -ItemType Directory -Force $OutputDirectory | Out-Null
Set-Location (Join-Path $PSScriptRoot '../..')
Write-Host "Windows session $((Get-Process -Id $PID).SessionId)"
# The official GNU Windows binary distribution, pinned to its published
# SHA256. No patched Emacs executable and no runtime package install.
if (-not $EmacsExe) {
    $archive = Join-Path $env:TEMP 'quiver-emacs-30.2.zip'
    $install = Join-Path $env:TEMP 'quiver-emacs-30.2'
    $url = 'https://gnu.cs.utah.edu/emacs/windows/emacs-30/emacs-30.2.zip'
    Invoke-WebRequest -Uri $url -OutFile $archive
    $hash = (Get-FileHash -Algorithm SHA256 $archive).Hash.ToLowerInvariant()
    if ($hash -ne '414d3a1a21147af257ebd98bdd15976fdcb5ed0563f6de89f76d4a4b5dad9c72') {
        throw "Emacs archive checksum mismatch: $hash"
    }
    Expand-Archive -Path $archive -DestinationPath $install -Force
    $EmacsExe = (Get-ChildItem $install -Filter emacs.exe -Recurse |
                 Where-Object { $_.Directory.Name -eq 'bin' } |
                 Select-Object -First 1).FullName
}
$EmacsExe = (Resolve-Path $EmacsExe).Path
Write-Host "Native Emacs executable: $EmacsExe"
$vswhere = Join-Path ([Environment]::GetFolderPath('ProgramFilesX86')) 'Microsoft Visual Studio/Installer/vswhere.exe'
$vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (-not $vs) { throw 'Visual C++ build tools are required' }
$vcvars = Join-Path $vs 'VC/Auxiliary/Build/vcvars64.bat'
$source = (Resolve-Path 'dev/windows/overlay-probe.cpp').Path
# Build outside the checkout; keep compiler and test logs in artifacts.
$helper = Join-Path $env:TEMP 'quiver-win32-probe.exe'
$obj = Join-Path $env:TEMP 'quiver-win32-probe.obj'
$build = Join-Path $env:TEMP 'quiver-win32-build.cmd'
$dpiLab = Join-Path $env:TEMP 'quiver-dpi-lab.exe'
$dpiSource = (Resolve-Path 'dev/windows/dpi-lab.cpp').Path
$dpiObj = Join-Path $env:TEMP 'quiver-dpi-lab.obj'
@(
    '@echo off',
    "call ""$vcvars""",
    'if errorlevel 1 exit /b 1',
    "cl /nologo /std:c++17 /EHsc /W4 /MT /Fo""$obj"" /Fe""$helper"" ""$source"" user32.lib gdi32.lib gdiplus.lib dwmapi.lib",
    'if errorlevel 1 exit /b 1',
    "cl /nologo /std:c++17 /EHsc /W4 /MT /Fo""$dpiObj"" /Fe""$dpiLab"" ""$dpiSource"" user32.lib"
) | Set-Content -Encoding ascii $build
& cmd.exe /d /c $build 2>&1 | Tee-Object (Join-Path $OutputDirectory 'build.log')
if ($LASTEXITCODE -ne 0) { throw "Native compilation failed: $LASTEXITCODE" }
# Exercise the actual installed build script, not a test-only substitute.
& pwsh -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $PWD 'build-windows.ps1') 2>&1 |
    Tee-Object (Join-Path $OutputDirectory 'installed-build.log')
if ($LASTEXITCODE -ne 0) { throw 'Installed Windows helper build failed' }
& python -m pip install --disable-pip-version-check 'Pillow==11.3.0'
if ($LASTEXITCODE -ne 0) { throw 'Pillow install failed' }
$originalScale = $null
$originalResolution = $null
$env:QUIVER_PROBE_SCALE = [string]$ScalePercent
try {
    if ($ConfigureDpi) {
        if ($env:GITHUB_ACTIONS -ne 'true') {
            throw 'Automatic scale configuration is only for disposable GitHub CI desktops. Set the scale manually for local tests.'
        }
        $originalScale = & $dpiLab query
        if ($LASTEXITCODE -ne 0 -or $originalScale -notmatch '^\d+$') {
            throw 'Cannot read original desktop scale'
        }
        $resolution = & $dpiLab resolution
        if ($LASTEXITCODE -ne 0 -or $resolution -notmatch '^\d+ \d+$') {
            throw 'Cannot read original desktop resolution'
        }
        $originalResolution = $resolution -split ' '
        & $dpiLab prepare-resolution $ScalePercent
        if ($LASTEXITCODE -ne 0) { throw 'Desktop cannot expose requested scale' }
        & $dpiLab set $ScalePercent
        if ($LASTEXITCODE -ne 0) { throw 'Cannot set requested desktop scale' }
        Start-Sleep -Seconds 2
        if ($ScalePercent -eq 150) {
            $env:QUIVER_PROBE_DPI_LAB = $dpiLab
        }
    }
    & python dev/windows/run-probe.py $EmacsExe $helper $OutputDirectory 2>&1 |
        Tee-Object (Join-Path $OutputDirectory 'probe.log')
    if ($LASTEXITCODE -ne 0) { throw "Win32 GUI probe failed: $LASTEXITCODE" }
} finally {
    if ($ConfigureDpi -and $null -ne $originalScale -and $originalScale -match '^\d+$') {
        $restoreFailed = $false
        & $dpiLab set $originalScale
        if ($LASTEXITCODE -ne 0) { $restoreFailed = $true }
        if ($null -ne $originalResolution) {
            & $dpiLab set-resolution $originalResolution[0] $originalResolution[1]
            if ($LASTEXITCODE -ne 0) { $restoreFailed = $true }
        }
        if ($restoreFailed) { throw 'Could not restore original desktop scale/resolution' }
    }
    Remove-Item Env:QUIVER_PROBE_SCALE -ErrorAction SilentlyContinue
    Remove-Item Env:QUIVER_PROBE_DPI_LAB -ErrorAction SilentlyContinue
}
