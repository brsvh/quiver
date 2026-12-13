# SPDX-License-Identifier: GPL-3.0-or-later
# Explicit build only. No downloads, administrator privileges or Emacs ABI.
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$source = Join-Path $root 'native/quiver-win32.cpp'
$header = Join-Path $root 'native/quiver-win32-surface.h'
if (-not (Test-Path -LiteralPath $source) -or -not (Test-Path -LiteralPath $header)) {
    throw 'Missing packaged Win32 build sources'
}
$vswhere = Join-Path ([Environment]::GetFolderPath('ProgramFilesX86')) 'Microsoft Visual Studio/Installer/vswhere.exe'
if (-not (Test-Path -LiteralPath $vswhere)) {
    throw 'Install Visual Studio Build Tools with Desktop development with C++'
}
$vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if ($LASTEXITCODE -ne 0 -or -not $vs) { throw 'Visual C++ x64 build tools not found' }
$vcvars = Join-Path $vs 'VC/Auxiliary/Build/vcvars64.bat'
$work = Join-Path $root ('.quiver-build.' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null
try {
    $env:QUIVER_VCVARS = $vcvars
    $env:QUIVER_SOURCE = $source
    $env:QUIVER_OBJ = Join-Path $work 'quiver-win32.obj'
    $env:QUIVER_EXE = Join-Path $work 'quiver-win32-helper.exe'
    $batch = Join-Path $work 'build.cmd'
    @(
        '@echo off',
        'call "%QUIVER_VCVARS%"',
        'if errorlevel 1 exit /b 1',
        'cl /nologo /std:c++17 /EHsc /W4 /MT /Fo"%QUIVER_OBJ%" /Fe"%QUIVER_EXE%" "%QUIVER_SOURCE%" user32.lib gdi32.lib gdiplus.lib dwmapi.lib'
    ) | Set-Content -Encoding ascii $batch
    & cmd.exe /d /c $batch
    if ($LASTEXITCODE -ne 0) { throw "Win32 build failed: $LASTEXITCODE" }
    $version = & $env:QUIVER_EXE --version
    if ($LASTEXITCODE -ne 0 -or $version -ne 'quiver-win32 1') {
        throw 'Built executable failed its protocol version check'
    }
    $destination = Join-Path $root 'quiver-win32-helper.exe'
    if ([IO.File]::Exists($destination)) {
        # Preserve the existing executable if replacement fails (e.g. a
        # live worker has it open). Clear Quiver and retry in that case.
        [IO.File]::Replace($env:QUIVER_EXE, $destination, $null)
    } else {
        [IO.File]::Move($env:QUIVER_EXE, $destination)
    }
    Write-Host "Built $destination. M-x quiver-refresh activates the new helper."
} finally {
    Remove-Item Env:QUIVER_VCVARS,Env:QUIVER_SOURCE,Env:QUIVER_OBJ,Env:QUIVER_EXE -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $work -Recurse -Force
}
