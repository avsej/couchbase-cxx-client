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
  Verifies precompiled Windows Conan 2 package bundles (.tgz) offline with
  --build=never using CMakeDeps, CMakeToolchain, and MSBuildDeps consumers.

.DESCRIPTION
  Restores couchbase-cxx-client-<ver>-windows-<arch>-conan2.tgz into a clean,
  isolated CONAN_HOME and proves zero-recompilation consumption (--build=never):
    1. Runs `conan test` (CMakeDeps + CMakeToolchain + VirtualRunEnv) across
       shared=True (Release + Debug, verifying standalone .pdb presence in
       the Conan package bin/ folder) and shared=False (Release + Debug).
    2. Verifies RelWithDebInfo compatibility resolves the prebuilt Release
       binary without triggering a source build.
    3. Verifies static CRT (compiler.runtime=static / /MT) is rejected with
       ConanInvalidConfiguration.
    4. Runs `conan install -g MSBuildDeps -g VirtualRunEnv --build=never` and
       compiles, links, and executes a real Visual Studio .vcxproj consumer in
       both Release (/MD) and Debug (/MDd) via MSBuild.exe.

  Run with -SelfTest to verify bundle discovery, version parsing, and
  MSBuildDeps .vcxproj XML generation without invoking Conan or MSBuild.

.EXAMPLE
  pwsh -NoProfile -File bin/test-windows-conan.ps1 -SelfTest

.EXAMPLE
  pwsh -NoProfile -File bin/test-windows-conan.ps1 `
    -ConanDir build/release/packaging/conan -Arch x64
#>
[CmdletBinding(DefaultParameterSetName = "Test")]
param(
  [Parameter(Mandatory = $true, ParameterSetName = "Test")]
  [string]$ConanDir,

  [Parameter(Mandatory = $true, ParameterSetName = "Test")]
  [ValidateSet("x64", "arm64")]
  [string]$Arch,

  [Parameter(ParameterSetName = "Test")]
  [string]$SourceDir = ".",

  [Parameter(ParameterSetName = "Test")]
  [string]$Version = "",

  [Parameter(ParameterSetName = "Test")]
  [switch]$SharedOnly,

  [Parameter(ParameterSetName = "Test")]
  [string]$ConanExe = "conan",

  [Parameter(Mandatory = $true, ParameterSetName = "SelfTest")]
  [switch]$SelfTest
)

$ErrorActionPreference = "Stop"

function Invoke-Checked([string]$FilePath, [string[]]$ArgumentList, [string]$Description) {
  Write-Host ">> $Description"
  & $FilePath @ArgumentList | Out-Host
  if ($LASTEXITCODE -ne 0) {
    throw "$Description failed with exit code $LASTEXITCODE"
  }
}

function Find-ConanBundle([string]$Dir, [string]$TargetArch, [string]$ExplicitVersion) {
  if (-not (Test-Path -LiteralPath $Dir)) {
    throw "Conan artifacts directory does not exist: $Dir"
  }
  $bundle = Get-ChildItem -Path $Dir -File -Filter "couchbase-cxx-client-*-windows-$TargetArch-conan2.tgz" |
    Select-Object -First 1
  if (-not $bundle) {
    throw "No couchbase-cxx-client-*-windows-$TargetArch-conan2.tgz found in $Dir"
  }
  $ver = $ExplicitVersion
  if ([string]::IsNullOrWhiteSpace($ver)) {
    if ($bundle.Name -match "^couchbase-cxx-client-(.+)-windows-$TargetArch-conan2\.tgz$") {
      $ver = $matches[1]
    } else {
      throw "Could not parse version from bundle filename: $($bundle.Name)"
    }
  }
  return @{
    BundlePath = $bundle.FullName
    Version    = $ver
  }
}

function Resolve-VisualStudioToolchain([string]$TargetArch = "x64") {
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
  $msbuild = Join-Path $vsPath "MSBuild\Current\Bin\MSBuild.exe"
  if (-not (Test-Path -LiteralPath $msbuild)) {
    throw "MSBuild.exe not found at $msbuild"
  }

  $platDir = if ($TargetArch -eq "arm64") { "ARM64" } else { "x64" }
  $toolset = "v143"
  $vcBase = Join-Path $vsPath "MSBuild\Microsoft\VC"
  if ((Test-Path -LiteralPath (Join-Path $vcBase "v180\Platforms\$platDir\PlatformToolsets\v145")) -or
      (Test-Path -LiteralPath (Join-Path $vcBase "v180\Platforms\x64\PlatformToolsets\v145"))) {
    $toolset = "v145"
  } elseif ((Test-Path -LiteralPath (Join-Path $vcBase "v170\Platforms\$platDir\PlatformToolsets\v143")) -or
            (Test-Path -LiteralPath (Join-Path $vcBase "v170\Platforms\x64\PlatformToolsets\v143"))) {
    $toolset = "v143"
  } elseif ((Test-Path -LiteralPath (Join-Path $vcBase "v160\Platforms\$platDir\PlatformToolsets\v142")) -or
            (Test-Path -LiteralPath (Join-Path $vcBase "v160\Platforms\x64\PlatformToolsets\v142"))) {
    $toolset = "v142"
  }

  return @{
    VsPath          = $vsPath
    MSBuild         = $msbuild
    PlatformToolset = $toolset
  }
}

function New-MSBuildDepsVcxprojXml(
  [string]$Platform,
  [string]$Toolset,
  [string]$ConanPropsPath
) {
  $escapedProps = [System.Security.SecurityElement]::Escape($ConanPropsPath)
  return @"
<?xml version="1.0" encoding="utf-8"?>
<Project DefaultTargets="Build" xmlns="http://schemas.microsoft.com/developer/msbuild/2003">
  <ItemGroup Label="ProjectConfigurations">
    <ProjectConfiguration Include="Debug|$Platform">
      <Configuration>Debug</Configuration>
      <Platform>$Platform</Platform>
    </ProjectConfiguration>
    <ProjectConfiguration Include="Release|$Platform">
      <Configuration>Release</Configuration>
      <Platform>$Platform</Platform>
    </ProjectConfiguration>
  </ItemGroup>
  <PropertyGroup Label="Globals">
    <ProjectGuid>{D6B2A4E0-4B1C-4A21-9A77-28C8F4A6A201}</ProjectGuid>
    <RootNamespace>conan_msbuild_smoke</RootNamespace>
  </PropertyGroup>
  <Import Project="`$(VCTargetsPath)\Microsoft.Cpp.Default.props" />
  <PropertyGroup Condition="'`$(Configuration)|`$(Platform)'=='Debug|$Platform'" Label="Configuration">
    <ConfigurationType>Application</ConfigurationType>
    <UseDebugLibraries>true</UseDebugLibraries>
    <PlatformToolset>$Toolset</PlatformToolset>
    <CharacterSet>Unicode</CharacterSet>
  </PropertyGroup>
  <PropertyGroup Condition="'`$(Configuration)|`$(Platform)'=='Release|$Platform'" Label="Configuration">
    <ConfigurationType>Application</ConfigurationType>
    <UseDebugLibraries>false</UseDebugLibraries>
    <PlatformToolset>$Toolset</PlatformToolset>
    <CharacterSet>Unicode</CharacterSet>
  </PropertyGroup>
  <Import Project="`$(VCTargetsPath)\Microsoft.Cpp.props" />
  <Import Project="$escapedProps" />
  <ItemDefinitionGroup Condition="'`$(Configuration)|`$(Platform)'=='Debug|$Platform'">
    <ClCompile>
      <WarningLevel>Level4</WarningLevel>
      <TreatWarningAsError>true</TreatWarningAsError>
      <LanguageStandard>stdcpp17</LanguageStandard>
      <RuntimeLibrary>MultiThreadedDebugDLL</RuntimeLibrary>
    </ClCompile>
    <Link>
      <SubSystem>Console</SubSystem>
    </Link>
  </ItemDefinitionGroup>
  <ItemDefinitionGroup Condition="'`$(Configuration)|`$(Platform)'=='Release|$Platform'">
    <ClCompile>
      <WarningLevel>Level4</WarningLevel>
      <TreatWarningAsError>true</TreatWarningAsError>
      <LanguageStandard>stdcpp17</LanguageStandard>
      <RuntimeLibrary>MultiThreadedDLL</RuntimeLibrary>
    </ClCompile>
    <Link>
      <SubSystem>Console</SubSystem>
    </Link>
  </ItemDefinitionGroup>
  <ItemGroup>
    <ClCompile Include="main.cxx" />
  </ItemGroup>
  <Import Project="`$(VCTargetsPath)\Microsoft.Cpp.targets" />
</Project>
"@
}

function Assert-PackagePdbPresent(
  [string]$ConanHome,
  [string]$BuildType
) {
  $pdbName = if ($BuildType -eq "Debug") { "couchbase_cxx_clientd.pdb" } else { "couchbase_cxx_client.pdb" }
  $found = Get-ChildItem -Path $ConanHome -Recurse -Filter $pdbName -File -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $found) {
    throw "Expected standalone PDB '$pdbName' inside restored Conan 2 cache ($ConanHome) ($BuildType)"
  }
  Write-Host "   PASS: Standalone PDB present in Conan cache: $($found.Name) ($([math]::Round($found.Length / 1MB, 2)) MiB)"
}

function Invoke-SelfTest {
  Write-Host "Running test-windows-conan.ps1 self-test..."
  $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("cxxcbc-conan-test-selftest-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
  try {
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    Set-Content (Join-Path $tmp "couchbase-cxx-client-1.6.0-dev.509-windows-x64-conan2.tgz") "tgz"
    $info = Find-ConanBundle -Dir $tmp -TargetArch "x64" -ExplicitVersion ""
    if ($info.Version -ne "1.6.0-dev.509") {
      throw "Self-test failed: expected 1.6.0-dev.509, got '$($info.Version)'"
    }
    [xml](New-MSBuildDepsVcxprojXml -Platform "x64" -Toolset "v143" -ConanPropsPath "C:\tmp\conan_couchbase_cxx_client.props") | Out-Null
    [xml](New-MSBuildDepsVcxprojXml -Platform "ARM64" -Toolset "v145" -ConanPropsPath "C:\tmp\conan_couchbase_cxx_client.props") | Out-Null
  } finally {
    if (Test-Path -LiteralPath $tmp) {
      Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
  }
  Write-Host "PASS: test-windows-conan.ps1 self-test."
}

if ($SelfTest) {
  Invoke-SelfTest
  exit 0
}

$repoRoot = (Resolve-Path -LiteralPath $SourceDir).Path
$conanDirPath = (Resolve-Path -LiteralPath $ConanDir).Path
$bundleInfo = Find-ConanBundle -Dir $conanDirPath -TargetArch $Arch -ExplicitVersion $Version
$ver = $bundleInfo.Version
$ref = "couchbase_cxx_client/$ver"
$conanArch = if ($Arch -eq "arm64") { "armv8" } else { "x86_64" }
$platform = if ($Arch -eq "arm64") { "ARM64" } else { "x64" }
$testPkgDir = Join-Path $repoRoot "cmake\windows\conan\test_package"
$smokeMain = Join-Path $testPkgDir "src\main.cxx"

$tc = Resolve-VisualStudioToolchain -TargetArch $Arch
Write-Host "Verifying Conan 2 bundle $($bundleInfo.BundlePath) (ref=$ref, arch=$conanArch, toolset=$($tc.PlatformToolset))"

$workRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("cxxcbc-conan-verify-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
$prevConanHome = $env:CONAN_HOME
try {
  $conanHome = Join-Path $workRoot "conan_home"
  New-Item -ItemType Directory -Force -Path $conanHome | Out-Null
  $env:CONAN_HOME = $conanHome

  Write-Host "`n=== 1. Restore Conan 2 cache bundle offline ==="
  Invoke-Checked $ConanExe @("profile", "detect", "--force") "Detect host Conan 2 profile"
  Invoke-Checked $ConanExe @("cache", "restore", $bundleInfo.BundlePath) "Restore Conan 2 cache bundle"
  Invoke-Checked $ConanExe @("list", "${ref}:*") "List restored Conan 2 packages"

  Write-Host "`n=== 2. Verify CMakeDeps + CMakeToolchain via conan test (--build=never) ==="
  $matrix = @(
    @{ Shared = "True";  BuildType = "Release"; RuntimeType = "Release" },
    @{ Shared = "True";  BuildType = "Debug";   RuntimeType = "Debug" }
  )
  if (-not $SharedOnly) {
    $matrix += @(
      @{ Shared = "False"; BuildType = "Release"; RuntimeType = "Release" },
      @{ Shared = "False"; BuildType = "Debug";   RuntimeType = "Debug" }
    )
  }

  foreach ($m in $matrix) {
    $label = "shared=$($m.Shared), build_type=$($m.BuildType)"
    $testWork = Join-Path $workRoot ("cmake_test_" + $m.Shared + "_" + $m.BuildType)
    Copy-Item -LiteralPath $testPkgDir -Destination $testWork -Recurse

    Invoke-Checked $ConanExe @(
      "test", $testWork, $ref,
      "-nr",
      "-s", "os=Windows",
      "-s", "arch=$conanArch",
      "-s", "compiler=msvc",
      "-s", "compiler.runtime=dynamic",
      "-s", "compiler.runtime_type=$($m.RuntimeType)",
      "-s", "compiler.cppstd=17",
      "-s", "build_type=$($m.BuildType)",
      "-o", "couchbase_cxx_client/*:shared=$($m.Shared)",
      "--build=never"
    ) "conan test CMakeDeps ($label)"

    if ($m.Shared -eq "True") {
      Assert-PackagePdbPresent -ConanHome $conanHome -BuildType $m.BuildType
    }
    Write-Host "   PASS: CMakeDeps consumer ($label) passed with --build=never."
  }

  Write-Host "`n=== 3. Verify RelWithDebInfo compatibility and static CRT (/MT) rejection ==="
  $compatDir = Join-Path $workRoot "compat_relwithdebinfo"
  New-Item -ItemType Directory -Force -Path $compatDir | Out-Null
  Invoke-Checked $ConanExe @(
    "install", "--requires=$ref",
    "-nr",
    "-g", "CMakeDeps",
    "-of", $compatDir,
    "-s", "os=Windows",
    "-s", "arch=$conanArch",
    "-s", "compiler=msvc",
    "-s", "compiler.runtime=dynamic",
    "-s", "compiler.runtime_type=Release",
    "-s", "compiler.cppstd=17",
    "-s", "build_type=RelWithDebInfo",
    "-o", "couchbase_cxx_client/*:shared=True",
    "--build=never"
  ) "conan install RelWithDebInfo compatibility check (--build=never)"
  Write-Host "   PASS: RelWithDebInfo resolved prebuilt Release binary via compatibility()."

  $mtOut = & $ConanExe install --requires=$ref -nr `
    -s os=Windows -s arch=$conanArch -s compiler=msvc `
    -s compiler.runtime=static -s compiler.runtime_type=Release `
    -s compiler.cppstd=17 -s build_type=Release `
    -o "couchbase_cxx_client/*:shared=True" --build=never 2>&1
  if ($LASTEXITCODE -eq 0) {
    throw "Expected compiler.runtime=static (/MT) to fail validation, but conan install succeeded!"
  }
  if (($mtOut -join "`n") -notmatch "compiler\.runtime=dynamic|Invalid configuration") {
    throw "Static CRT failed without expected ConanInvalidConfiguration message:`n$($mtOut -join "`n")"
  }
  Write-Host "   PASS: Static CRT (compiler.runtime=static) rejected cleanly."

  $missingOut = & $ConanExe install --requires=$ref -nr `
    -s os=Windows -s arch=$conanArch -s compiler=msvc -s compiler.version=192 `
    -s compiler.runtime=dynamic -s compiler.runtime_type=Release `
    -s compiler.cppstd=17 -s build_type=Release `
    -o "couchbase_cxx_client/*:shared=True" --build=missing 2>&1
  if ($LASTEXITCODE -eq 0) {
    throw "Expected --build=missing on unmatched compiler.version=192 to fail, but conan install succeeded!"
  }
  if (($missingOut -join "`n") -notmatch "prebuilt Windows binaries only|Invalid configuration") {
    throw "--build=missing failed without expected prebuilt-only error:`n$($missingOut -join "`n")"
  }
  Write-Host "   PASS: --build=missing on unmatched compiler cleanly rejected (no empty package)."

  Write-Host "`n=== 4. Verify MSBuildDeps .vcxproj consumer (Release & Debug, --build=never) ==="
  $msDir = Join-Path $workRoot "msbuild_consumer"
  New-Item -ItemType Directory -Force -Path $msDir | Out-Null
  Copy-Item -LiteralPath $smokeMain -Destination (Join-Path $msDir "main.cxx")

  foreach ($cfg in @("Release", "Debug")) {
    Invoke-Checked $ConanExe @(
      "install", "--requires=$ref",
      "-nr",
      "-g", "MSBuildDeps",
      "-g", "VirtualRunEnv",
      "-of", $msDir,
      "-s", "os=Windows",
      "-s", "arch=$conanArch",
      "-s", "compiler=msvc",
      "-s", "compiler.runtime=dynamic",
      "-s", "compiler.runtime_type=$cfg",
      "-s", "compiler.cppstd=17",
      "-s", "build_type=$cfg",
      "-o", "couchbase_cxx_client/*:shared=True",
      "--build=never"
    ) "conan install MSBuildDeps ($cfg)"
  }

  $propsPath = Join-Path $msDir "conan_couchbase_cxx_client.props"
  if (-not (Test-Path -LiteralPath $propsPath)) {
    throw "Expected MSBuildDeps props file not generated: $propsPath"
  }
  $projPath = Join-Path $msDir "conan_msbuild_smoke.vcxproj"
  Set-Content -LiteralPath $projPath -Value (New-MSBuildDepsVcxprojXml -Platform $platform -Toolset $tc.PlatformToolset -ConanPropsPath $propsPath) -Encoding UTF8

  foreach ($cfg in @("Release", "Debug")) {
    # Re-generate conanrun.bat for the active config so PATH points at the matching Release/Debug DLL bin/.
    Invoke-Checked $ConanExe @(
      "install", "--requires=$ref",
      "-nr",
      "-g", "VirtualRunEnv",
      "-of", $msDir,
      "-s", "os=Windows",
      "-s", "arch=$conanArch",
      "-s", "compiler=msvc",
      "-s", "compiler.runtime=dynamic",
      "-s", "compiler.runtime_type=$cfg",
      "-s", "compiler.cppstd=17",
      "-s", "build_type=$cfg",
      "-o", "couchbase_cxx_client/*:shared=True",
      "--build=never"
    ) "Refresh VirtualRunEnv ($cfg)"

    $outDir = Join-Path $msDir "out\$cfg\"
    Invoke-Checked $tc.MSBuild @($projPath, "/nologo", "/v:m", "/t:Build", "/p:Configuration=$cfg", "/p:Platform=$platform", "/p:OutDir=$outDir") "Build MSBuildDeps .vcxproj ($cfg|$platform)"

    $exe = Join-Path $outDir "conan_msbuild_smoke.exe"
    $runBat = Join-Path $msDir "conanrun.bat"
    $runOut = cmd /c "`"$runBat`" >nul && `"$exe`""
    if ($LASTEXITCODE -ne 0) {
      throw "MSBuildDeps consumer $exe failed with exit code $LASTEXITCODE"
    }
    if (($runOut -join "`n") -notmatch "CONSUMER_SMOKE_OK") {
      throw "MSBuildDeps consumer $exe did not print CONSUMER_SMOKE_OK: $($runOut -join "`n")"
    }
    Write-Host "   PASS: MSBuildDeps .vcxproj (shared=True, $cfg|$platform) built and printed CONSUMER_SMOKE_OK."
  }

  if (-not $SharedOnly) {
    $msStaticDir = Join-Path $workRoot "msbuild_static_consumer"
    New-Item -ItemType Directory -Force -Path $msStaticDir | Out-Null
    Copy-Item -LiteralPath $smokeMain -Destination (Join-Path $msStaticDir "main.cxx")
    Invoke-Checked $ConanExe @(
      "install", "--requires=$ref",
      "-nr",
      "-g", "MSBuildDeps",
      "-of", $msStaticDir,
      "-s", "os=Windows",
      "-s", "arch=$conanArch",
      "-s", "compiler=msvc",
      "-s", "compiler.runtime=dynamic",
      "-s", "compiler.runtime_type=Release",
      "-s", "compiler.cppstd=17",
      "-s", "build_type=Release",
      "-o", "couchbase_cxx_client/*:shared=False",
      "--build=never"
    ) "conan install MSBuildDeps (shared=False, Release)"
    $staticProps = Join-Path $msStaticDir "conan_couchbase_cxx_client.props"
    $staticProj = Join-Path $msStaticDir "conan_msbuild_static_smoke.vcxproj"
    Set-Content -LiteralPath $staticProj -Value (New-MSBuildDepsVcxprojXml -Platform $platform -Toolset $tc.PlatformToolset -ConanPropsPath $staticProps) -Encoding UTF8
    $staticOutDir = Join-Path $msStaticDir "out\Release\"
    Invoke-Checked $tc.MSBuild @($staticProj, "/nologo", "/v:m", "/t:Build", "/p:Configuration=Release", "/p:Platform=$platform", "/p:OutDir=$staticOutDir") "Build MSBuildDeps .vcxproj (shared=False, Release|$platform)"
    $staticExe = Join-Path $staticOutDir "conan_msbuild_static_smoke.exe"
    $staticRunOut = & $staticExe
    if ($LASTEXITCODE -ne 0 -or (($staticRunOut -join "`n") -notmatch "CONSUMER_SMOKE_OK")) {
      throw "MSBuildDeps static consumer failed: exit=$LASTEXITCODE output=$($staticRunOut -join "`n")"
    }
    Write-Host "   PASS: MSBuildDeps .vcxproj (shared=False, Release|$platform) built and printed CONSUMER_SMOKE_OK."
  }

  Write-Host "`nALL WINDOWS CONAN 2 VERIFICATION CHECKS PASSED ($Arch)."
} finally {
  $env:CONAN_HOME = $prevConanHome
  if (Test-Path -LiteralPath $workRoot) {
    Remove-Item -LiteralPath $workRoot -Recurse -Force -ErrorAction SilentlyContinue
  }
}
