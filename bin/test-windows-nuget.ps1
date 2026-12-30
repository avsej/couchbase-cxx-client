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
  Verifies precompiled Couchbase.CxxClient native NuGet packages (.nupkg)
  against real Visual Studio MSBuild (.vcxproj) consumers.

.DESCRIPTION
  Runs an offline, zero-credential verification suite against a local NuGet
  folder feed:
    1. Audits every .nupkg in -NuGetDir: enforces NuGet.org's 250 MiB size
       limit, parses the embedded .nuspec, and verifies DLL-only contents (no
       couchbase_cxx_client_static*.lib and no .exe binaries). Signature
       verification via `nuget verify` awaits Authenticode/NuGet signing
       (CXXCBC-1409).
    2. Restores Couchbase.CxxClient (pulling Couchbase.CxxClient.runtime.win-<arch>
       transitively) and optional .symbols from the local folder feed into a
       fresh C++17 .vcxproj using MSBuild /t:Restore (PackageReference).
    3. Builds and runs both Release (/MD) and Debug (/MDd) configurations under
       /W4 /WX with zero manual include, lib, or DLL-copy settings; verifies
       matching DLL + PDB auto-copy to $(OutDir) and dumpbin /dependents CRT
       consistency; verifies MSBuild /t:Clean removes copied runtime files.
    4. Verifies the packages.config direct-Import integration pattern compiles,
       links, copies runtime files, and executes cleanly.
    5. Verifies the static CRT (/MT) diagnostic guardrail rejects /MT builds
       with a clear MSBuild error.

  Run with -SelfTest to verify helper logic and package constraint checks
  against temporary fixtures without invoking MSBuild.

.EXAMPLE
  pwsh -NoProfile -File bin/test-windows-nuget.ps1 -SelfTest

.EXAMPLE
  pwsh -NoProfile -File bin/test-windows-nuget.ps1 -NuGetDir nuget-out -Arch x64
#>
[CmdletBinding(DefaultParameterSetName = "Test")]
param(
  [Parameter(Mandatory = $true, ParameterSetName = "Test")]
  [string]$NuGetDir,

  [Parameter(Mandatory = $true, ParameterSetName = "Test")]
  [ValidateSet("x64", "arm64")]
  [string]$Arch,

  [Parameter(ParameterSetName = "Test")]
  [string]$Version = "",

  [Parameter(ParameterSetName = "Test")]
  [int]$MaxPackageSizeMiB = 250,

  [Parameter(Mandatory = $true, ParameterSetName = "SelfTest")]
  [switch]$SelfTest
)

$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

function Invoke-Checked([string]$FilePath, [string[]]$ArgumentList, [string]$Description) {
  Write-Host ">> $Description"
  & $FilePath @ArgumentList
  if ($LASTEXITCODE -ne 0) {
    throw "$Description failed with exit code $LASTEXITCODE"
  }
}

function Resolve-NuGetVersionFromFeed([string]$FeedDir, [string]$ExplicitVersion) {
  if (-not [string]::IsNullOrWhiteSpace($ExplicitVersion)) {
    return $ExplicitVersion.Trim()
  }
  $meta = Get-ChildItem -Path $FeedDir -File -Filter "Couchbase.CxxClient.*.nupkg" |
    Where-Object { $_.Name -notmatch '^Couchbase\.CxxClient\.runtime\.' } |
    Select-Object -First 1
  if (-not $meta) {
    throw "Could not locate Couchbase.CxxClient.<version>.nupkg in $FeedDir"
  }
  if ($meta.Name -match '^Couchbase\.CxxClient\.(.+)\.nupkg$') {
    return $matches[1]
  }
  throw "Could not parse version from $($meta.Name)"
}

function Resolve-VisualStudioToolchain([string]$TargetArch) {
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

  $hostArch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToLowerInvariant()
  $hostDir = if ($hostArch -eq "arm64") { "Hostarm64" } else { "Hostx64" }
  $dumpbin = Get-ChildItem -Path (Join-Path $vsPath "VC\Tools\MSVC") -Recurse -Filter "dumpbin.exe" -File -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -match "$hostDir\\(x64|arm64)\\dumpbin\.exe$" } |
    Select-Object -First 1

  return @{
    VsPath          = $vsPath
    MSBuild         = $msbuild
    PlatformToolset = $toolset
    Dumpbin         = if ($dumpbin) { $dumpbin.FullName } else { $null }
  }
}

function Test-NuGetPackageArchive([string]$NupkgPath, [int]$MaxSizeMiB) {
  $info = Get-Item -LiteralPath $NupkgPath
  $maxBytes = [int64]$MaxSizeMiB * 1024 * 1024
  if ($info.Length -ge $maxBytes) {
    throw "$($info.Name) exceeds $MaxSizeMiB MiB limit ($([math]::Round($info.Length / 1MB, 2)) MiB)"
  }
  $archive = [System.IO.Compression.ZipFile]::OpenRead($NupkgPath)
  try {
    $entries = @($archive.Entries | ForEach-Object { $_.FullName -replace '\\', '/' })
    $nuspec = $archive.Entries | Where-Object { $_.FullName -match '^[^/]+\.nuspec$' } | Select-Object -First 1
    if (-not $nuspec) {
      throw "$($info.Name) is missing a root .nuspec"
    }
    $reader = [System.IO.StreamReader]::new($nuspec.Open())
    try {
      [xml]$doc = $reader.ReadToEnd()
      $pkgId = $doc.package.metadata.id
      if (-not $pkgId) { throw "$($info.Name) has empty metadata.id" }
    } finally {
      $reader.Dispose()
    }
    foreach ($e in $entries) {
      if ($e -match 'couchbase_cxx_client_static.*\.lib$|\.exe$|(^|/)cbc\.pdb$|(^|/)fit_performer\.pdb$') {
        throw "Forbidden entry '$e' found inside DLL-only NuGet package $($info.Name)"
      }
    }
    return $entries
  } finally {
    $archive.Dispose()
  }
}

function New-NuGetConfigXml([string]$FeedDir) {
  $escaped = [System.Security.SecurityElement]::Escape($FeedDir)
  return @"
<?xml version="1.0" encoding="utf-8"?>
<configuration>
  <packageSources>
    <clear />
    <add key="local" value="$escaped" />
  </packageSources>
</configuration>
"@
}

function Get-ConsumerSmokeSource {
  return @'
#include <couchbase/best_effort_retry_strategy.hxx>
#include <couchbase/cluster.hxx>
#include <couchbase/codec/raw_string_transcoder.hxx>
#include <couchbase/codec/tao_json_serializer.hxx>
#include <couchbase/error_codes.hxx>
#include <couchbase/fail_fast_retry_strategy.hxx>
#include <couchbase/mutation_token.hxx>
#include <couchbase/upsert_options.hxx>

#include <chrono>
#include <iostream>
#include <memory>
#include <string>

struct custom_retry_strategy final : public couchbase::retry_strategy {
  auto retry_after(const couchbase::retry_request& /* req */,
                   couchbase::retry_reason /* reason */) -> couchbase::retry_action override
  {
    return couchbase::retry_action::do_not_retry();
  }

  [[nodiscard]] auto to_string() const -> std::string override
  {
    return "custom_retry_strategy";
  }
};

int
main()
{
  auto ec = couchbase::errc::make_error_code(couchbase::errc::common::invalid_argument);
  if (!ec || ec.message().empty()) {
    return 1;
  }

  couchbase::upsert_options opts{};
  opts.expiry(std::chrono::seconds{ 30 });
  opts.expiry(std::chrono::system_clock::now() + std::chrono::seconds{ 60 });

  auto json_bytes = couchbase::codec::tao_json_serializer::serialize(
    tao::json::value{ { "hello", "nuget" } });
  auto decoded = couchbase::codec::tao_json_serializer::deserialize<tao::json::value>(json_bytes);
  if (decoded.at("hello").get_string() != "nuget") {
    return 2;
  }
  auto raw_encoded = couchbase::codec::raw_string_transcoder::encode(std::string{ "abc" });
  if (raw_encoded.data.size() != 3) {
    return 3;
  }

  auto best_effort = couchbase::make_best_effort_retry_strategy();
  couchbase::retry_strategy* base_ptr = best_effort.get();
  if (dynamic_cast<couchbase::best_effort_retry_strategy*>(base_ptr) == nullptr) {
    return 4;
  }
  auto fail_fast = couchbase::make_fail_fast_retry_strategy();
  auto custom = std::make_shared<custom_retry_strategy>();

  couchbase::cluster_options cluster_opts{ "Administrator", "password" };
  cluster_opts.default_retry_strategy(custom);
  couchbase::cluster c{};
  (void)c;
  (void)fail_fast;

  std::cout << "CONSUMER_SMOKE_OK\n";
  return 0;
}
'@
}

function New-PackageReferenceVcxprojXml(
  [string]$Platform,
  [string]$Toolset,
  [string]$NuGetVersion,
  [string]$SymbolsPackageId
) {
  $symRef = if ($SymbolsPackageId) {
    "`n    <PackageReference Include=`"$SymbolsPackageId`" Version=`"$NuGetVersion`" />"
  } else {
    ""
  }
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
    <ProjectGuid>{D6B2A4E0-4B1C-4A21-9A77-28C8F4A6A101}</ProjectGuid>
    <RootNamespace>consumer_smoke</RootNamespace>
    <EnableNativePackageReferenceSupport>true</EnableNativePackageReferenceSupport>
    <RestoreProjectStyle>PackageReference</RestoreProjectStyle>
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
  <ItemDefinitionGroup Condition="'`$(Configuration)|`$(Platform)'=='Debug|$Platform'">
    <ClCompile>
      <WarningLevel>Level4</WarningLevel>
      <TreatWarningAsError>true</TreatWarningAsError>
      <LanguageStandard>stdcpp17</LanguageStandard>
      <RuntimeLibrary Condition="'`$(TestStaticCrt)' != 'true'">MultiThreadedDebugDLL</RuntimeLibrary>
      <RuntimeLibrary Condition="'`$(TestStaticCrt)' == 'true'">MultiThreadedDebug</RuntimeLibrary>
    </ClCompile>
    <Link>
      <SubSystem>Console</SubSystem>
      <GenerateDebugInformation>true</GenerateDebugInformation>
    </Link>
  </ItemDefinitionGroup>
  <ItemDefinitionGroup Condition="'`$(Configuration)|`$(Platform)'=='Release|$Platform'">
    <ClCompile>
      <WarningLevel>Level4</WarningLevel>
      <TreatWarningAsError>true</TreatWarningAsError>
      <LanguageStandard>stdcpp17</LanguageStandard>
      <RuntimeLibrary Condition="'`$(TestStaticCrt)' != 'true'">MultiThreadedDLL</RuntimeLibrary>
      <RuntimeLibrary Condition="'`$(TestStaticCrt)' == 'true'">MultiThreaded</RuntimeLibrary>
    </ClCompile>
    <Link>
      <SubSystem>Console</SubSystem>
      <GenerateDebugInformation>true</GenerateDebugInformation>
    </Link>
  </ItemDefinitionGroup>
  <ItemGroup>
    <ClCompile Include="main.cxx" />
  </ItemGroup>
  <ItemGroup>
    <PackageReference Include="Couchbase.CxxClient" Version="$NuGetVersion" />$symRef
  </ItemGroup>
  <Import Project="`$(VCTargetsPath)\Microsoft.Cpp.targets" />
</Project>
"@
}

function New-PackagesConfigVcxprojXml(
  [string]$Platform,
  [string]$Toolset,
  [string]$MetaPropsPath,
  [string]$MetaTargetsPath,
  [string]$RuntimeTargetsPath,
  [string]$SymbolsTargetsPath
) {
  $symImport = if ($SymbolsTargetsPath) {
    "`n  <Import Project=`"$SymbolsTargetsPath`" />"
  } else {
    ""
  }
  return @"
<?xml version="1.0" encoding="utf-8"?>
<Project DefaultTargets="Build" xmlns="http://schemas.microsoft.com/developer/msbuild/2003">
  <Import Project="$MetaPropsPath" />
  <ItemGroup Label="ProjectConfigurations">
    <ProjectConfiguration Include="Release|$Platform">
      <Configuration>Release</Configuration>
      <Platform>$Platform</Platform>
    </ProjectConfiguration>
  </ItemGroup>
  <PropertyGroup Label="Globals">
    <ProjectGuid>{D6B2A4E0-4B1C-4A21-9A77-28C8F4A6A102}</ProjectGuid>
    <RootNamespace>consumer_pkgcfg</RootNamespace>
  </PropertyGroup>
  <Import Project="`$(VCTargetsPath)\Microsoft.Cpp.Default.props" />
  <PropertyGroup Label="Configuration">
    <ConfigurationType>Application</ConfigurationType>
    <UseDebugLibraries>false</UseDebugLibraries>
    <PlatformToolset>$Toolset</PlatformToolset>
    <CharacterSet>Unicode</CharacterSet>
  </PropertyGroup>
  <Import Project="`$(VCTargetsPath)\Microsoft.Cpp.props" />
  <ItemDefinitionGroup>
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
  <Import Project="$RuntimeTargetsPath" />$symImport
  <Import Project="$MetaTargetsPath" />
</Project>
"@
}

function Assert-ConsumerOutput(
  [string]$OutDir,
  [string]$Config,
  [bool]$ExpectSymbols,
  [string]$DumpbinPath
) {
  $isDebug = ($Config -eq "Debug")
  $expectedDll = if ($isDebug) { "couchbase_cxx_clientd.dll" } else { "couchbase_cxx_client.dll" }
  $wrongDll = if ($isDebug) { "couchbase_cxx_client.dll" } else { "couchbase_cxx_clientd.dll" }
  $expectedPdb = if ($isDebug) { "couchbase_cxx_clientd.pdb" } else { "couchbase_cxx_client.pdb" }

  $exe = Join-Path $OutDir "consumer_smoke.exe"
  if (-not (Test-Path -LiteralPath $exe)) {
    $exe = Join-Path $OutDir "consumer_pkgcfg.exe"
  }
  if (-not (Test-Path -LiteralPath $exe)) {
    throw "Consumer executable not found in $OutDir"
  }
  if (-not (Test-Path -LiteralPath (Join-Path $OutDir $expectedDll))) {
    throw "Expected $expectedDll to be copied automatically to $OutDir"
  }
  if (Test-Path -LiteralPath (Join-Path $OutDir $wrongDll)) {
    throw "Unexpected $wrongDll found in $OutDir for $Config build"
  }
  if ($ExpectSymbols -and (-not (Test-Path -LiteralPath (Join-Path $OutDir $expectedPdb)))) {
    throw "Expected $expectedPdb to be copied automatically to $OutDir"
  }

  if ($DumpbinPath) {
    $deps = (& $DumpbinPath /nologo /dependents $exe) -join "`n"
    if ($deps -notmatch [regex]::Escape($expectedDll)) {
      throw "dumpbin /dependents on $exe did not list $expectedDll"
    }
    if ($isDebug) {
      if ($deps -notmatch 'VCRUNTIME140D\.dll|MSVCP140D\.dll') {
        throw "Debug consumer $exe did not link Debug CRT (*140D.dll)"
      }
    } else {
      if ($deps -match 'VCRUNTIME140D\.dll|MSVCP140D\.dll') {
        throw "Release consumer $exe unexpectedly linked Debug CRT (*140D.dll)"
      }
    }
  }

  $out = & $exe
  if ($LASTEXITCODE -ne 0) {
    throw "$exe exited with code $LASTEXITCODE"
  }
  if (($out -join "`n") -notmatch "CONSUMER_SMOKE_OK") {
    throw "$exe output did not contain CONSUMER_SMOKE_OK: $($out -join "`n")"
  }
  Write-Host "   PASS: $Config build linked $expectedDll$(if ($ExpectSymbols) { " + $expectedPdb" }) and printed CONSUMER_SMOKE_OK."
}

function Invoke-SelfTest {
  Write-Host "Running test-windows-nuget.ps1 self-test..."
  $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("cxxcbc-nuget-test-selftest-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
  try {
    $feed = Join-Path $tmp "feed"
    New-Item -ItemType Directory -Force -Path $feed | Out-Null

    # 1. Version auto-discovery ignores runtime packages.
    $goodStage = Join-Path $tmp "good"
    New-Item -ItemType Directory -Force -Path $goodStage | Out-Null
    Set-Content (Join-Path $goodStage "Couchbase.CxxClient.nuspec") '<package><metadata><id>Couchbase.CxxClient</id><version>1.6.0-dev.42</version></metadata></package>'
    [System.IO.Compression.ZipFile]::CreateFromDirectory($goodStage, (Join-Path $feed "Couchbase.CxxClient.1.6.0-dev.42.nupkg"))
    [System.IO.Compression.ZipFile]::CreateFromDirectory($goodStage, (Join-Path $feed "Couchbase.CxxClient.runtime.win-x64.1.6.0-dev.42.nupkg"))

    $detected = Resolve-NuGetVersionFromFeed -FeedDir $feed -ExplicitVersion ""
    if ($detected -ne "1.6.0-dev.42") {
      throw "Self-test failed: expected version 1.6.0-dev.42, got '$detected'"
    }
    Test-NuGetPackageArchive -NupkgPath (Join-Path $feed "Couchbase.CxxClient.1.6.0-dev.42.nupkg") -MaxSizeMiB 250 | Out-Null

    # 2. Generated XML files are well-formed.
    [xml](New-NuGetConfigXml -FeedDir $feed) | Out-Null
    [xml](New-PackageReferenceVcxprojXml -Platform "x64" -Toolset "v143" -NuGetVersion "1.6.0" -SymbolsPackageId "Couchbase.CxxClient.runtime.win-x64.symbols") | Out-Null
    [xml](New-PackagesConfigVcxprojXml -Platform "ARM64" -Toolset "v143" -MetaPropsPath "a.props" -MetaTargetsPath "a.targets" -RuntimeTargetsPath "r.targets" -SymbolsTargetsPath "s.targets") | Out-Null

    # 3. Forbidden static .lib detection fails cleanly.
    $badStage = Join-Path $tmp "bad"
    New-Item -ItemType Directory -Force -Path $badStage | Out-Null
    Set-Content (Join-Path $badStage "Bad.nuspec") '<package><metadata><id>Bad</id></metadata></package>'
    Set-Content (Join-Path $badStage "couchbase_cxx_client_static.lib") "nope"
    $badPkg = Join-Path $tmp "Bad.1.0.0.nupkg"
    [System.IO.Compression.ZipFile]::CreateFromDirectory($badStage, $badPkg)
    $failed = $false
    try {
      Test-NuGetPackageArchive -NupkgPath $badPkg -MaxSizeMiB 250 | Out-Null
    } catch {
      $failed = $true
    }
    if (-not $failed) {
      throw "Self-test failed: expected Test-NuGetPackageArchive to reject static .lib"
    }
  } finally {
    if (Test-Path -LiteralPath $tmp) {
      Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
  }
  Write-Host "PASS: test-windows-nuget.ps1 self-test."
}

if ($SelfTest) {
  Invoke-SelfTest
  exit 0
}

$feedDir = (Resolve-Path -LiteralPath $NuGetDir).Path
$nugetVer = Resolve-NuGetVersionFromFeed -FeedDir $feedDir -ExplicitVersion $Version
$platform = if ($Arch -eq "arm64") { "ARM64" } else { "x64" }
$rid = "win-$Arch"
$runtimeId = "Couchbase.CxxClient.runtime.$rid"
$symbolsId = "$runtimeId.symbols"

Write-Host "Verifying Native NuGet packages (arch=$Arch, platform=$platform, version=$nugetVer) in $feedDir"

Write-Host "`n=== 1. Structural & size audit of .nupkg files ==="
$allPkgs = @(Get-ChildItem -Path $feedDir -File -Filter "*.nupkg" | Sort-Object Name)
if ($allPkgs.Count -eq 0) {
  throw "No .nupkg files found in $feedDir"
}
foreach ($pkg in $allPkgs) {
  $entries = Test-NuGetPackageArchive -NupkgPath $pkg.FullName -MaxSizeMiB $MaxPackageSizeMiB
  Write-Host "   PASS: $($pkg.Name) ($([math]::Round($pkg.Length / 1MB, 2)) MiB, $($entries.Count) entries, DLL-only)"
}

$metaPkgPath = Join-Path $feedDir "Couchbase.CxxClient.$nugetVer.nupkg"
$runtimePkgPath = Join-Path $feedDir "$runtimeId.$nugetVer.nupkg"
$symbolsPkgPath = Join-Path $feedDir "$symbolsId.$nugetVer.nupkg"
if (-not (Test-Path -LiteralPath $metaPkgPath)) { throw "Missing meta package: $metaPkgPath" }
if (-not (Test-Path -LiteralPath $runtimePkgPath)) { throw "Missing runtime package: $runtimePkgPath" }
$hasSymbols = Test-Path -LiteralPath $symbolsPkgPath

$tc = Resolve-VisualStudioToolchain -TargetArch $Arch
Write-Host "Visual Studio: $($tc.VsPath) (PlatformToolset=$($tc.PlatformToolset))"

$workRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("cxxcbc-nuget-verify-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
try {
  Write-Host "`n=== 2. Verify PackageReference .vcxproj restore, Release & Debug build, run, and Clean ==="
  $prDir = Join-Path $workRoot "pkgref"
  $pkgCache = Join-Path $workRoot "global_packages"
  New-Item -ItemType Directory -Force -Path $prDir, $pkgCache | Out-Null

  Set-Content -LiteralPath (Join-Path $prDir "NuGet.Config") -Value (New-NuGetConfigXml -FeedDir $feedDir) -Encoding UTF8
  Set-Content -LiteralPath (Join-Path $prDir "main.cxx") -Value (Get-ConsumerSmokeSource) -Encoding UTF8
  $prProj = Join-Path $prDir "consumer_smoke.vcxproj"
  Set-Content -LiteralPath $prProj -Value (New-PackageReferenceVcxprojXml `
    -Platform $platform `
    -Toolset $tc.PlatformToolset `
    -NuGetVersion $nugetVer `
    -SymbolsPackageId $(if ($hasSymbols) { $symbolsId } else { "" })) -Encoding UTF8

  Invoke-Checked $tc.MSBuild @($prProj, "/nologo", "/v:m", "/t:Restore", "/p:RestorePackagesPath=$pkgCache") "Restore PackageReference .vcxproj from local feed"

  foreach ($cfg in @("Release", "Debug")) {
    $outDir = Join-Path $prDir "out\$cfg\"
    Invoke-Checked $tc.MSBuild @($prProj, "/nologo", "/v:m", "/t:Build", "/p:Configuration=$cfg", "/p:Platform=$platform", "/p:OutDir=$outDir") "Build PackageReference .vcxproj ($cfg|$platform)"
    Assert-ConsumerOutput -OutDir $outDir -Config $cfg -ExpectSymbols $hasSymbols -DumpbinPath $tc.Dumpbin

    Invoke-Checked $tc.MSBuild @($prProj, "/nologo", "/v:m", "/t:Clean", "/p:Configuration=$cfg", "/p:Platform=$platform", "/p:OutDir=$outDir") "Clean PackageReference .vcxproj ($cfg|$platform)"
    $dllName = if ($cfg -eq "Debug") { "couchbase_cxx_clientd.dll" } else { "couchbase_cxx_client.dll" }
    $pdbName = if ($cfg -eq "Debug") { "couchbase_cxx_clientd.pdb" } else { "couchbase_cxx_client.pdb" }
    if (Test-Path -LiteralPath (Join-Path $outDir $dllName)) {
      throw "Clean did not remove $dllName from $outDir"
    }
    if ($hasSymbols -and (Test-Path -LiteralPath (Join-Path $outDir $pdbName))) {
      throw "Clean did not remove $pdbName from $outDir"
    }
  }

  Write-Host "`n=== 3. Verify static CRT (/MT) diagnostic guardrail ==="
  $mtOutDir = Join-Path $prDir "out\MT\"
  $mtOutput = & $tc.MSBuild $prProj /nologo /v:m /t:Build /p:Configuration=Release "/p:Platform=$platform" "/p:OutDir=$mtOutDir" /p:TestStaticCrt=true 2>&1
  if ($LASTEXITCODE -eq 0) {
    throw "Expected static CRT (/MT) build to fail with diagnostic error, but MSBuild succeeded!"
  }
  if (($mtOutput -join "`n") -notmatch "dynamic MSVC runtime") {
    throw "Static CRT (/MT) failed, but without expected diagnostic message:`n$($mtOutput -join "`n")"
  }
  Write-Host "   PASS: Static CRT (/MT) rejected cleanly with clear diagnostic error."

  Write-Host "`n=== 4. Verify packages.config direct-Import .vcxproj integration ==="
  $pcDir = Join-Path $workRoot "pkgcfg"
  $pcPkgs = Join-Path $pcDir "packages"
  New-Item -ItemType Directory -Force -Path $pcDir, $pcPkgs | Out-Null
  $metaExtracted = Join-Path $pcPkgs "Couchbase.CxxClient.$nugetVer"
  $rtExtracted = Join-Path $pcPkgs "$runtimeId.$nugetVer"
  [System.IO.Compression.ZipFile]::ExtractToDirectory($metaPkgPath, $metaExtracted)
  [System.IO.Compression.ZipFile]::ExtractToDirectory($runtimePkgPath, $rtExtracted)
  $symTargets = ""
  if ($hasSymbols) {
    $symExtracted = Join-Path $pcPkgs "$symbolsId.$nugetVer"
    [System.IO.Compression.ZipFile]::ExtractToDirectory($symbolsPkgPath, $symExtracted)
    $symTargets = Join-Path $symExtracted "build\native\$symbolsId.targets"
  }

  Set-Content -LiteralPath (Join-Path $pcDir "main.cxx") -Value (Get-ConsumerSmokeSource) -Encoding UTF8
  $pcProj = Join-Path $pcDir "consumer_pkgcfg.vcxproj"
  Set-Content -LiteralPath $pcProj -Value (New-PackagesConfigVcxprojXml `
    -Platform $platform `
    -Toolset $tc.PlatformToolset `
    -MetaPropsPath (Join-Path $metaExtracted "build\native\Couchbase.CxxClient.props") `
    -MetaTargetsPath (Join-Path $metaExtracted "build\native\Couchbase.CxxClient.targets") `
    -RuntimeTargetsPath (Join-Path $rtExtracted "build\native\$runtimeId.targets") `
    -SymbolsTargetsPath $symTargets) -Encoding UTF8

  $pcOutDir = Join-Path $pcDir "out\Release\"
  Invoke-Checked $tc.MSBuild @($pcProj, "/nologo", "/v:m", "/t:Build", "/p:Configuration=Release", "/p:Platform=$platform", "/p:OutDir=$pcOutDir") "Build packages.config-style .vcxproj (Release|$platform)"
  Assert-ConsumerOutput -OutDir $pcOutDir -Config "Release" -ExpectSymbols $hasSymbols -DumpbinPath $tc.Dumpbin

  Write-Host "`nALL WINDOWS NUGET VERIFICATION CHECKS PASSED ($Arch)."
} finally {
  if (Test-Path -LiteralPath $workRoot) {
    Remove-Item -LiteralPath $workRoot -Recurse -Force -ErrorAction SilentlyContinue
  }
}
