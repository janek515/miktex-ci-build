<#
.SYNOPSIS
  Turns a MiKTeX "ninja install" tree into a self-contained, zipped folder.

.DESCRIPTION
  - deploys the Qt runtime (DLLs + plugins) with windeployqt
  - copies every other non-system DLL the binaries import (e.g. ICU) from
    the given search directories, following dependencies transitively
  - strips debug/link leftovers (.pdb, .ilk, .exp, .lib)
  - fails if any binary imports a DLL that is neither shipped nor part of
    Windows / the Visual C++ runtime (the VC++ redistributable is NOT shipped)
  - zips the result as <OutputZip> with a single top-level folder "MiKTeX"

.EXAMPLE
  .github/scripts/package-windows.ps1 -InstallPrefix C:\miktex-dev `
      -QtBinDir C:\Qt\6.10.3\msvc2022_64\bin -DllSearchDirs C:\icu\bin64 `
      -OutputZip C:\out\miktex.zip
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory)] [string] $InstallPrefix,
  [Parameter(Mandatory)] [string] $QtBinDir,
  [string[]] $DllSearchDirs = @(),
  [Parameter(Mandatory)] [string] $OutputZip,
  [string] $StagingDir = (Join-Path ([IO.Path]::GetTempPath()) "miktex-package-$PID")
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Find-Dumpbin {
  $cmd = Get-Command dumpbin.exe -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
  if (Test-Path $vswhere) {
    $vs = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if ($vs) {
      $found = Get-ChildItem "$vs\VC\Tools\MSVC\*\bin\Hostx64\x64\dumpbin.exe" -ErrorAction SilentlyContinue |
        Sort-Object FullName | Select-Object -Last 1
      if ($found) { return $found.FullName }
    }
  }
  throw 'dumpbin.exe not found (run from a VS developer environment)'
}

$dumpbin = Find-Dumpbin
$importCache = @{}

# Names of the DLLs a PE file imports (normal + delay-load).
function Get-Imports([string] $file) {
  if ($importCache.ContainsKey($file)) { return $importCache[$file] }
  $out = & $dumpbin /nologo /dependents $file
  if ($LASTEXITCODE -ne 0) { throw "dumpbin failed on $file" }
  $names = @($out | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^[^\s]+\.dll$' } |
    ForEach-Object { $_.ToLowerInvariant() } | Sort-Object -Unique)
  $importCache[$file] = $names
  return $names
}

$system32 = Join-Path $env:SystemRoot 'System32'
# Visual C++ runtime: deliberately not shipped (install the VC++ redistributable).
$vcRuntime = '^(msvcp140(_\w+)?|vcruntime140(_\w+)?|concrt140|vcomp140|vccorlib140)\.dll$'

function Test-ProvidedByWindows([string] $dll) {
  if ($dll -match '^(api|ext)-ms-') { return $true }
  if ($dll -match $vcRuntime) { return $true }
  # A DLL only present in System32 because the VC++ redist is installed was handled above;
  # anything else found there ships with Windows.
  return (Test-Path (Join-Path $system32 $dll))
}

$bin = Join-Path $InstallPrefix 'texmf\miktex\bin\x64'
if (-not (Test-Path $bin)) { throw "not a MiKTeX install tree: $bin missing" }

Write-Host "== Removing debug/link leftovers"
Get-ChildItem $InstallPrefix -Recurse -Include *.pdb, *.ilk, *.exp, *.lib | Remove-Item -Force

Write-Host "== Deploying Qt"
$windeployqt = Join-Path $QtBinDir 'windeployqt.exe'
$qtBinaries = Get-ChildItem -Path "$bin\*" -File -Include *.exe, *.dll |
  Where-Object { $_.Name -notmatch '^Qt6' -and ((Get-Imports $_.FullName) -match '^qt6\w+\.dll$') }
foreach ($b in $qtBinaries) {
  Write-Host "   $($b.Name)"
  & $windeployqt --release --dir $bin --no-translations --no-compiler-runtime --no-opengl-sw `
      --no-system-d3d-compiler --no-system-dxc-compiler --no-quick-import --verbose 0 $b.FullName
  if ($LASTEXITCODE -ne 0) { throw "windeployqt failed on $($b.Name)" }
}

# windeployqt also copies some Windows system DLLs (e.g. System32\icuuc.dll,
# which Qt uses). Those exist on every target machine and must not be shipped.
foreach ($f in Get-ChildItem -Path "$bin\*" -File -Include *.dll) {
  $sys = Join-Path $system32 $f.Name
  if ((Test-Path $sys) -and ((Get-FileHash $sys).Hash -eq (Get-FileHash $f.FullName).Hash)) {
    Write-Host "   removing copy of system DLL $($f.Name)"
    Remove-Item $f.FullName -Force
  }
}

# Every PE file in the tree, with the directory Windows will look in for its
# dependencies. Programs in bin\x64\internal and Qt plugins in bin\x64\<type>
# get their MiKTeX/Qt DLLs from bin\x64 (already loaded by the host process,
# or via the PATH MiKTeX sets up), so bin\x64 counts for them too.
function Get-PEFiles { Get-ChildItem $InstallPrefix -Recurse -File -Include *.exe, *.dll }

Write-Host "== Copying other required DLLs"
$searchDirs = @($DllSearchDirs) + @($QtBinDir) | Where-Object { $_ -and (Test-Path $_) }
do {
  $copied = 0
  foreach ($pe in Get-PEFiles) {
    foreach ($dll in Get-Imports $pe.FullName) {
      if (Test-Path (Join-Path $pe.DirectoryName $dll)) { continue }
      if (Test-Path (Join-Path $bin $dll)) { continue }
      if (Test-ProvidedByWindows $dll) { continue }
      foreach ($dir in $searchDirs) {
        $src = Join-Path $dir $dll
        if (Test-Path $src) {
          Write-Host "   $dll  <-  $dir  (needed by $($pe.Name))"
          Copy-Item $src $bin
          $copied++
          break
        }
      }
    }
  }
} while ($copied -gt 0)

Write-Host "== Verifying dependencies"
$missing = @()
foreach ($pe in Get-PEFiles) {
  foreach ($dll in Get-Imports $pe.FullName) {
    if ((Test-Path (Join-Path $pe.DirectoryName $dll)) -or (Test-Path (Join-Path $bin $dll)) -or
        (Test-ProvidedByWindows $dll)) { continue }
    $missing += "$($pe.FullName.Substring($InstallPrefix.Length)) -> $dll"
  }
}
if ($missing) {
  $missing | ForEach-Object { Write-Host "   MISSING: $_" }
  throw "$($missing.Count) unresolved DLL import(s)"
}
Write-Host "   all imports resolved"

Write-Host "== Zipping"
if (Test-Path $StagingDir) { Remove-Item $StagingDir -Recurse -Force }
New-Item -ItemType Directory $StagingDir | Out-Null
$root = Join-Path $StagingDir 'MiKTeX'
Copy-Item (Join-Path $InstallPrefix 'texmf') $root -Recurse
Copy-Item (Join-Path $PSScriptRoot 'README-windows-zip.txt') (Join-Path $root 'README.txt')

$zipDir = Split-Path -Parent ([IO.Path]::GetFullPath($OutputZip))
New-Item -ItemType Directory -Force $zipDir | Out-Null
if (Test-Path $OutputZip) { Remove-Item $OutputZip -Force }
$7z = Get-Command 7z.exe -ErrorAction SilentlyContinue
if ($7z) {
  Push-Location $StagingDir
  try {
    & $7z.Source a -tzip -mx=7 -bso0 -bsp0 $OutputZip 'MiKTeX'
    if ($LASTEXITCODE -ne 0) { throw '7z failed' }
  } finally { Pop-Location }
} else {
  Compress-Archive -Path $root -DestinationPath $OutputZip
}
Remove-Item $StagingDir -Recurse -Force

$size = [math]::Round((Get-Item $OutputZip).Length / 1MB, 1)
Write-Host "== Done: $OutputZip ($size MB)"
