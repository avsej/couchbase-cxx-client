#  Copyright 2026-Present Couchbase, Inc.
#
#  Licensed under the Apache License, Version 2.0 (the "License");
#  you may not use this file except in compliance with the License.
#  You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
#  Unless required by applicable law or agreed to in writing, software
#  distributed under the License is distributed on an "AS IS" BASIS,
#  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
#  See the License for the specific language governing permissions and
#  limitations under the License.

<#
.SYNOPSIS
  Builds dual-configuration (RelWithDebInfo /MD + Debug /MDd) Windows binary
  packages (ZIP archives and WiX v4 MSI installer) with SHA-256 checksums.

.DESCRIPTION
  Drives the Windows packaging build from a clean source checkout:
    1. Imports the Visual Studio MSVC environment via vswhere + vcvarsall.bat
       and ensures Ninja and standalone CMake (when installed) are on PATH.
    2. Optionally installs WiX Toolset v4 and WixToolset.UI.wixext via dotnet.
    3. Builds Debug (/MDd) explicit shipping targets (couchbase_cxx_client,
       bundling_target) and prunes intermediate .obj/.lib files to conserve
       disk space on constrained runners such as windows-11-arm.
    4. Builds RelWithDebInfo (/MD) explicit shipping targets (including cbc
       and fit_performer), packaging_windows_zip, and packaging_windows_msi.
    5. Runs the conditional Authenticode signing hook (deferred to CXXCBC-1409)
       and writes a SHA-256 checksum manifest for all .zip and .msi artifacts.

  Run with -SelfTest to exercise the pure helper functions (CMake argument
  construction, debug build-tree pruning, and SHA-256 manifest generation)
  against temporary fixture directories without invoking a compiler.

.EXAMPLE
  pwsh -NoProfile -File bin/build-windows-packages.ps1 -SelfTest

.EXAMPLE
  pwsh -NoProfile -File bin/build-windows-packages.ps1 -Arch x64 -BuildRoot build -InstallWix
#>
[CmdletBinding(DefaultParameterSetName = "Build")]
param(
  [Parameter(Mandatory = $true, ParameterSetName = "Build")]
  [ValidateSet("x64", "arm64")]
  [string]$Arch,

  [Parameter(ParameterSetName = "Build")]
  [string]$SourceDir = ".",

  [Parameter(ParameterSetName = "Build")]
  [string]$BuildRoot = "build",

  [Parameter(ParameterSetName = "Build")]
  [string]$CacheOption = "sccache",

  [Parameter(ParameterSetName = "Build")]
  [switch]$InstallWix,

  [Parameter(ParameterSetName = "Build")]
  [string]$WixVersion = "4.0.6",

  [Parameter(ParameterSetName = "Build")]
  [switch]$SkipMsi,

  [Parameter(ParameterSetName = "Build")]
  [string]$VcVarsVer = "",

  [Parameter(Mandatory = $true, ParameterSetName = "SelfTest")]
  [switch]$SelfTest
)

$ErrorActionPreference = "Stop"

function Invoke-Checked([string]$FilePath, [string[]]$ArgumentList, [string]$Description) {
  Write-Host ">> $Description"
  & $FilePath @ArgumentList
  if ($LASTEXITCODE -ne 0) {
    throw "$Description failed with exit code $LASTEXITCODE"
  }
}

function Get-OpenSslNoAsmFlag([string]$TargetArch) {
  if ($TargetArch -eq "arm64") { return "ON" }
  return "OFF"
}

function Get-DebugCMakeArgs(
  [string]$SourcePath,
  [string]$DebugBuildDir,
  [string]$TargetArch,
  [string]$CacheOpt
) {
  $noAsm = Get-OpenSslNoAsmFlag -TargetArch $TargetArch
  return @(
    "-S", $SourcePath,
    "-B", $DebugBuildDir,
    "-G", "Ninja",
    "-DCMAKE_C_COMPILER=cl",
    "-DCMAKE_CXX_COMPILER=cl",
    "-DCMAKE_BUILD_TYPE=Debug",
    "-DCACHE_OPTION=$CacheOpt",
    "-DOPENSSL_NO_ASM=$noAsm",
    "-DCOUCHBASE_CXX_CLIENT_INSTALL=ON",
    "-DCOUCHBASE_CXX_CLIENT_PACKAGE_BUILD=ON",
    "-DCOUCHBASE_CXX_CLIENT_STATIC_BORINGSSL=ON",
    "-DCOUCHBASE_CXX_CLIENT_BUILD_SHARED=ON",
    "-DCOUCHBASE_CXX_CLIENT_BUILD_STATIC=ON",
    "-DCOUCHBASE_CXX_CLIENT_BUILD_OPENTELEMETRY=ON",
    "-DCOUCHBASE_CXX_CLIENT_BUILD_COUCHBASE2=ON",
    "-DCOUCHBASE_CXX_CLIENT_BUILD_TOOLS=OFF",
    "-DCOUCHBASE_CXX_CLIENT_BUILD_FIT_PERFORMER=OFF",
    "-DCOUCHBASE_CXX_CLIENT_BUILD_TESTS=OFF",
    "-DCOUCHBASE_CXX_CLIENT_BUILD_CNG_TESTS=OFF",
    "-DCOUCHBASE_CXX_CLIENT_BUILD_EXAMPLES=OFF",
    "-DCOUCHBASE_CXX_CLIENT_BUILD_DOCS=OFF"
  )
}

function Get-ReleaseCMakeArgs(
  [string]$SourcePath,
  [string]$ReleaseBuildDir,
  [string]$DebugBuildDir,
  [string]$TargetArch,
  [string]$CacheOpt
) {
  $noAsm = Get-OpenSslNoAsmFlag -TargetArch $TargetArch
  $debugDirForward = $DebugBuildDir -replace '\\', '/'
  return @(
    "-S", $SourcePath,
    "-B", $ReleaseBuildDir,
    "-G", "Ninja",
    "-DCMAKE_C_COMPILER=cl",
    "-DCMAKE_CXX_COMPILER=cl",
    "-DCMAKE_BUILD_TYPE=RelWithDebInfo",
    "-DCACHE_OPTION=$CacheOpt",
    "-DOPENSSL_NO_ASM=$noAsm",
    "-DCOUCHBASE_CXX_CLIENT_INSTALL=ON",
    "-DCOUCHBASE_CXX_CLIENT_PACKAGE_BUILD=ON",
    "-DCOUCHBASE_CXX_CLIENT_STATIC_BORINGSSL=ON",
    "-DCOUCHBASE_CXX_CLIENT_BUILD_SHARED=ON",
    "-DCOUCHBASE_CXX_CLIENT_BUILD_STATIC=ON",
    "-DCOUCHBASE_CXX_CLIENT_BUILD_OPENTELEMETRY=ON",
    "-DCOUCHBASE_CXX_CLIENT_BUILD_COUCHBASE2=ON",
    "-DCOUCHBASE_CXX_CLIENT_BUILD_TOOLS=ON",
    "-DCOUCHBASE_CXX_CLIENT_BUILD_FIT_PERFORMER=ON",
    "-DCOUCHBASE_CXX_CLIENT_BUILD_TESTS=OFF",
    "-DCOUCHBASE_CXX_CLIENT_BUILD_CNG_TESTS=OFF",
    "-DCOUCHBASE_CXX_CLIENT_BUILD_EXAMPLES=OFF",
    "-DCOUCHBASE_CXX_CLIENT_BUILD_DOCS=OFF",
    "-DCOUCHBASE_CXX_CLIENT_WINDOWS_TARGETS=ON",
    "-DCOUCHBASE_CXX_CLIENT_WINDOWS_DEBUG_BUILD_DIR=$debugDirForward"
  )
}

function Remove-IntermediateDebugObjects([string]$DebugBuildDir) {
  if (-not (Test-Path -LiteralPath $DebugBuildDir)) {
    throw "Debug build directory does not exist: $DebugBuildDir"
  }
  # Remove intermediate .obj files and the unbundled static intermediate archive while keeping
  # _deps/*.lib intact so cmake_install.cmake rules for vendored submodules remain valid.
  Get-ChildItem -Path $DebugBuildDir -Recurse -Filter "*.obj" -File -ErrorAction SilentlyContinue |
    Remove-Item -Force -ErrorAction SilentlyContinue
  $intermediate = Join-Path $DebugBuildDir "couchbase_cxx_client_static_intermediate.lib"
  if (Test-Path -LiteralPath $intermediate) {
    Remove-Item -LiteralPath $intermediate -Force -ErrorAction SilentlyContinue
  }
}

function Get-VcVarsArchArg([string]$TargetArch) {
  $hostArch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToLowerInvariant()
  if ($hostArch -eq "x64" -and $TargetArch -eq "arm64") {
    return "amd64_arm64"
  }
  if ($hostArch -eq "arm64" -and $TargetArch -eq "x64") {
    return "arm64_x64"
  }
  return $TargetArch
}

function Write-PackageChecksums([string]$OutputDir, [string]$TargetArch = "") {
  $files = @(Get-ChildItem -Path $OutputDir -File |
    Where-Object {
      $_.Extension -in @(".zip", ".msi") -and
      ([string]::IsNullOrEmpty($TargetArch) -or $_.Name -match "-windows-$([regex]::Escape($TargetArch))(-|\.zip$|\.msi$)")
    } |
    Sort-Object Name)
  if ($files.Count -eq 0) {
    throw "No .zip or .msi artifacts found in $OutputDir"
  }

  $msi = $files | Where-Object { $_.Extension -eq ".msi" } | Select-Object -First 1
  if ($msi) {
    $baseName = $msi.BaseName
  } else {
    $sdkZip = $files | Where-Object { $_.Name -notmatch "-pdb\.zip$|-fit-performer\.zip$" } | Select-Object -First 1
    $baseName = if ($sdkZip) { $sdkZip.BaseName } else { $files[0].BaseName }
  }

  $shaFile = Join-Path $OutputDir "$baseName.sha256.txt"
  $lines = foreach ($f in $files) {
    $hash = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    "$hash  $($f.Name)"
  }
  Set-Content -Path $shaFile -Value $lines -Encoding ASCII
  return $shaFile
}

function Import-MsvcEnvironment([string]$TargetArch, [string]$ToolsetVer = "") {
  $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
  if (-not (Test-Path -LiteralPath $vswhere)) {
    throw "vswhere.exe not found at $vswhere"
  }
  $vcComp = if ($TargetArch -eq "arm64") {
    "Microsoft.VisualStudio.Component.VC.Tools.ARM64"
  } else {
    "Microsoft.VisualStudio.Component.VC.Tools.x86.x64"
  }
  $vsPath = & $vswhere -latest -products * -requires $vcComp -property installationPath
  if (-not $vsPath) {
    $vsPath = & $vswhere -latest -products * -property installationPath
  }
  if (-not $vsPath) {
    throw "Visual Studio installation not found via vswhere"
  }
  Write-Host "Visual Studio: $vsPath"

  $vcvars = Join-Path $vsPath "VC\Auxiliary\Build\vcvarsall.bat"
  if (-not (Test-Path -LiteralPath $vcvars)) {
    throw "vcvarsall.bat not found at $vcvars"
  }

  $vcvarsArg = Get-VcVarsArchArg -TargetArch $TargetArch
  $vcvarsCmd = "`"$vcvars`" $vcvarsArg"
  if (-not [string]::IsNullOrWhiteSpace($ToolsetVer)) {
    $vcvarsCmd += " -vcvars_ver=$ToolsetVer"
  }
  $envLines = cmd /c "$vcvarsCmd >nul && set"
  if ($LASTEXITCODE -ne 0) {
    throw "vcvarsall.bat ($vcvarsCmd) failed with exit code $LASTEXITCODE"
  }

  $importedVars = @(
    "PATH", "INCLUDE", "LIB", "LIBPATH",
    "WindowsSdkDir", "WindowsSDKVersion", "VCToolsInstallDir", "VSCMD_ARG_TGT_ARCH"
  )
  foreach ($line in $envLines) {
    if ($line -match '^([^=]+)=(.*)$') {
      $name = $matches[1]
      $val = $matches[2]
      if ($name -in $importedVars) {
        [Environment]::SetEnvironmentVariable($name, $val, "Process")
      }
    }
  }

  $vsNinja = Join-Path $vsPath "Common7\IDE\CommonExtensions\Microsoft\CMake\Ninja"
  if ((Test-Path -LiteralPath $vsNinja) -and ($env:PATH -notlike "*$vsNinja*")) {
    $env:PATH = "$vsNinja;$env:PATH"
  }
  # Prefer standalone CMake (often newer than VS's bundled CMake) for CPack WiX v4 features.
  if (Test-Path -LiteralPath "C:\Program Files\CMake\bin\cmake.exe") {
    $env:PATH = "C:\Program Files\CMake\bin;$env:PATH"
  }
  $dotnetTools = Join-Path $env:USERPROFILE ".dotnet\tools"
  if ((Test-Path -LiteralPath $dotnetTools) -and ($env:PATH -notlike "*$dotnetTools*")) {
    $env:PATH = "$dotnetTools;$env:PATH"
  }
}

function Install-WixToolset([string]$Version) {
  $dotnetTools = Join-Path $env:USERPROFILE ".dotnet\tools"
  if ((Test-Path -LiteralPath $dotnetTools) -and ($env:PATH -notlike "*$dotnetTools*")) {
    $env:PATH = "$dotnetTools;$env:PATH"
  }
  $existingWix = Get-Command wix -ErrorAction SilentlyContinue
  if (-not $existingWix) {
    Invoke-Checked "dotnet" @("tool", "install", "--global", "wix", "--version", $Version) "Install WiX Toolset v$Version"
    if ($env:PATH -notlike "*$dotnetTools*") {
      $env:PATH = "$dotnetTools;$env:PATH"
    }
  } else {
    $installedVer = (& wix --version 2>$null) -join ""
    if ($installedVer -notmatch "^$([regex]::Escape($Version))(\+|$)") {
      Invoke-Checked "dotnet" @("tool", "update", "--global", "wix", "--version", $Version) "Align WiX Toolset to v$Version"
    }
  }
  Invoke-Checked "wix" @("--version") "Verify wix CLI"
  Invoke-Checked "wix" @("extension", "add", "--global", "WixToolset.UI.wixext/$Version") "Install WixToolset.UI.wixext/$Version"
}

function Assert-CMakeVersionForMsi {
  $verLine = (& cmake --version | Select-Object -First 1)
  if ($verLine -match 'cmake version (\d+)\.(\d+)') {
    $major = [int]$matches[1]
    $minor = [int]$matches[2]
    if ($major -lt 4 -or ($major -eq 4 -and $minor -lt 2)) {
      throw "packaging_windows_msi requires CMake >= 4.2 for CPACK_WIX_CAB_PER_COMPONENT (found: $verLine)."
    }
  }
}

function Invoke-SelfTest {
  Write-Host "Running build-windows-packages.ps1 self-test..."

  # 1. CMake argument construction for x64 vs arm64.
  $dbgX64 = Get-DebugCMakeArgs -SourcePath "src" -DebugBuildDir "out\debug" -TargetArch "x64" -CacheOpt "sccache"
  if ($dbgX64 -notcontains "-DCMAKE_C_COMPILER=cl" -or $dbgX64 -notcontains "-DCMAKE_CXX_COMPILER=cl") {
    throw "Self-test failed: Debug args must pin MSVC cl.exe"
  }
  if ($dbgX64 -notcontains "-DOPENSSL_NO_ASM=OFF") {
    throw "Self-test failed: x64 must set OPENSSL_NO_ASM=OFF"
  }
  $relArm = Get-ReleaseCMakeArgs -SourcePath "src" -ReleaseBuildDir "out\rel" -DebugBuildDir "C:\tmp\dbg" -TargetArch "arm64" -CacheOpt "sccache"
  if ($relArm -notcontains "-DOPENSSL_NO_ASM=ON") {
    throw "Self-test failed: arm64 must set OPENSSL_NO_ASM=ON"
  }
  if ($relArm -notcontains "-DCOUCHBASE_CXX_CLIENT_WINDOWS_DEBUG_BUILD_DIR=C:/tmp/dbg") {
    throw "Self-test failed: debug build dir path must be normalized with forward slashes"
  }

  $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("cxxcbc-build-selftest-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
  try {
    # 2. Intermediate Debug pruning keeps shipped files and install scripts, removes .obj and _deps/*.lib.
    $dbgDir = Join-Path $tmp "debug"
    New-Item -ItemType Directory -Force -Path (Join-Path $dbgDir "CMakeFiles\obj"), (Join-Path $dbgDir "_deps\grpc-build"), (Join-Path $dbgDir "_deps\json-build") | Out-Null
    Set-Content (Join-Path $dbgDir "CMakeFiles\obj\foo.cxx.obj") "obj"
    Set-Content (Join-Path $dbgDir "_deps\grpc-build\grpc.lib") "lib"
    Set-Content (Join-Path $dbgDir "couchbase_cxx_client_static_intermediate.lib") "inter"
    Set-Content (Join-Path $dbgDir "cmake_install.cmake") "install"
    Set-Content (Join-Path $dbgDir "_deps\json-build\cmake_install.cmake") "json-install"
    Set-Content (Join-Path $dbgDir "couchbase_cxx_clientd.dll") "dll"
    Set-Content (Join-Path $dbgDir "couchbase_cxx_clientd.lib") "imp"
    Set-Content (Join-Path $dbgDir "couchbase_cxx_clientd.pdb") "pdb"
    Set-Content (Join-Path $dbgDir "couchbase_cxx_client_staticd.lib") "static"

    Remove-IntermediateDebugObjects -DebugBuildDir $dbgDir
    foreach ($removed in @("CMakeFiles\obj\foo.cxx.obj", "couchbase_cxx_client_static_intermediate.lib")) {
      if (Test-Path (Join-Path $dbgDir $removed)) { throw "Self-test failed: expected $removed to be pruned" }
    }
    foreach ($kept in @("cmake_install.cmake", "_deps\grpc-build\grpc.lib", "_deps\json-build\cmake_install.cmake", "couchbase_cxx_clientd.dll", "couchbase_cxx_clientd.lib", "couchbase_cxx_clientd.pdb", "couchbase_cxx_client_staticd.lib")) {
      if (-not (Test-Path (Join-Path $dbgDir $kept))) { throw "Self-test failed: expected $kept to be preserved" }
    }

    # 3. SHA-256 manifest generation (positive + empty-dir failure).
    $outDir = Join-Path $tmp "packages"
    New-Item -ItemType Directory -Force -Path $outDir | Out-Null
    $emptyFailed = $false
    try { Write-PackageChecksums -OutputDir $outDir | Out-Null } catch { $emptyFailed = $true }
    if (-not $emptyFailed) { throw "Self-test failed: empty directory should fail checksum generation" }

    Set-Content -Path (Join-Path $outDir "couchbase-cxx-client-1.6.0-windows-x64.zip") -Value "sdk" -NoNewline
    Set-Content -Path (Join-Path $outDir "couchbase-cxx-client-1.6.0-windows-x64-pdb.zip") -Value "pdb" -NoNewline
    Set-Content -Path (Join-Path $outDir "couchbase-cxx-client-1.6.0-windows-x64.msi") -Value "msi" -NoNewline
    $shaPath = Write-PackageChecksums -OutputDir $outDir
    if ((Split-Path $shaPath -Leaf) -ne "couchbase-cxx-client-1.6.0-windows-x64.sha256.txt") {
      throw "Self-test failed: unexpected checksum filename $shaPath"
    }
    $lines = @(Get-Content $shaPath)
    if ($lines.Count -ne 3) {
      throw "Self-test failed: expected 3 checksum lines, got $($lines.Count)"
    }
    foreach ($line in $lines) {
      if ($line -notmatch '^[0-9a-f]{64}  couchbase-cxx-client-1\.6\.0-windows-x64') {
        throw "Self-test failed: malformed checksum line: $line"
      }
    }
  }
  finally {
    Remove-Item -Recurse -Force -Path $tmp -ErrorAction SilentlyContinue
  }

  Write-Host "PASS: build-windows-packages.ps1 self-test."
}

if ($SelfTest) {
  Invoke-SelfTest
  exit 0
}

$resolvedSource = (Resolve-Path -LiteralPath $SourceDir).Path
$resolvedBuildRoot = if ([System.IO.Path]::IsPathRooted($BuildRoot)) { $BuildRoot } else { Join-Path (Get-Location).Path $BuildRoot }
$debugDir = Join-Path $resolvedBuildRoot "debug"
$releaseDir = Join-Path $resolvedBuildRoot "release"
$outputDir = Join-Path $releaseDir "packaging\windows"

if ($InstallWix) {
  Install-WixToolset -Version $WixVersion
}

Import-MsvcEnvironment -TargetArch $Arch -ToolsetVer $VcVarsVer

Write-Host "`n=== Toolchain & Disk Space ==="
Invoke-Checked "cmake" @("--version") "Check CMake version"
Invoke-Checked "ninja" @("--version") "Check Ninja version"
if (Get-Command sccache -ErrorAction SilentlyContinue) {
  Invoke-Checked "sccache" @("--version") "Check sccache version"
}
if (-not $SkipMsi) {
  Assert-CMakeVersionForMsi
  Invoke-Checked "wix" @("--version") "Check WiX version"
}
Write-Host "MSVC cl.exe: $((Get-Command cl.exe -ErrorAction Stop).Source)"
Get-PSDrive -PSProvider FileSystem | Format-Table Name, @{N='FreeGB';E={[math]::Round($_.Free/1GB,2)}} -AutoSize

Write-Host "`n=== 1. Build Debug (/MDd) libraries ==="
$debugArgs = Get-DebugCMakeArgs -SourcePath $resolvedSource -DebugBuildDir $debugDir -TargetArch $Arch -CacheOpt $CacheOption
Invoke-Checked "cmake" $debugArgs "Configure Debug ($Arch)"
# Explicit shipping targets only (never ALL_BUILD; cf. CXXCBC-830).
Invoke-Checked "cmake" @("--build", $debugDir, "--target", "couchbase_cxx_client", "bundling_target") "Build Debug shipping targets ($Arch)"
Remove-IntermediateDebugObjects -DebugBuildDir $debugDir
Get-PSDrive -PSProvider FileSystem | Format-Table Name, @{N='FreeGB';E={[math]::Round($_.Free/1GB,2)}} -AutoSize

Write-Host "`n=== 2. Build RelWithDebInfo (/MD) libraries, tools, and packages ==="
$releaseArgs = Get-ReleaseCMakeArgs -SourcePath $resolvedSource -ReleaseBuildDir $releaseDir -DebugBuildDir $debugDir -TargetArch $Arch -CacheOpt $CacheOption
Invoke-Checked "cmake" $releaseArgs "Configure RelWithDebInfo ($Arch)"
Invoke-Checked "cmake" @("--build", $releaseDir, "--target", "couchbase_cxx_client", "bundling_target", "cbc", "fit_performer") "Build RelWithDebInfo shipping targets ($Arch)"
Invoke-Checked "cmake" @("--build", $releaseDir, "--target", "packaging_windows_zip") "Build Windows ZIP archives ($Arch)"
Write-Host ">> Measured binary & ZIP sizes ($Arch)"
Get-ChildItem -Path $debugDir, $releaseDir, $outputDir -File -ErrorAction SilentlyContinue |
  Where-Object { $_.Name -match '^(couchbase_cxx_client|cbc|fit_performer|couchbase-cxx-client-).*\.(dll|lib|pdb|exe|zip)$' } |
  Sort-Object Name |
  Format-Table Name, @{N='MiB';E={[math]::Round($_.Length/1MB,2)}} -AutoSize
if (-not $SkipMsi) {
  Invoke-Checked "cmake" @("--build", $releaseDir, "--target", "packaging_windows_msi") "Build Windows WiX MSI installer ($Arch)"
}

Write-Host "`n=== 3. Authenticode signing hook (CXXCBC-1409) ==="
Write-Host "Authenticode signing is not configured yet (tracked in CXXCBC-1409); continuing with unsigned artifacts."

Write-Host "`n=== 4. Generate SHA-256 checksums ==="
$shaFile = Write-PackageChecksums -OutputDir $outputDir -TargetArch $Arch
Get-Content $shaFile
Get-ChildItem -Path $outputDir -File |
  Where-Object { $_.Extension -in @(".zip", ".msi", ".txt") } |
  Sort-Object Name |
  Format-Table Name, @{N='MiB';E={[math]::Round($_.Length/1MB,2)}} -AutoSize
