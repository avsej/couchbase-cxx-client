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
  Verifies precompiled Windows ZIP archives and optional WiX MSI installer
  outside the couchbase-cxx-client source tree.

.DESCRIPTION
  Validates generated Windows packages from a clean temporary directory:
    1. Unpacks the main SDK .zip and overlays -pdb.zip into the same root,
       asserting single top-level directory parity, required binaries/headers/
       licenses, and absence of fit_performer.exe and vendored-not-installed.
    2. Runs cbc.exe version/--json, inspects DLL exports and RSDS PDB paths
       with dumpbin (zero llhttp_ leaks, no build-host drive letter), and
       builds + executes an external C++17 /W4 /WX consumer in all four modes
       (Shared/Static x Release/Debug).
    3. Unpacks and verifies the separate -fit-performer.zip archive when present
       (or required via -RequireFitPerformer).
    4. With -TestMsi, runs silent msiexec /i, verifies zero-CMAKE_PREFIX_PATH
       CMake Package Registry discovery for both shared and static packages,
       PATH and COUCHBASE_CXX_ROOT setup, default exclusion of fit_performer,
       and clean silent msiexec /x uninstall.

  Run with -SelfTest to verify all layout, export, and RSDS assertions against
  synthetic fixture archives (both positive and negative cases) without a
  compiler or administrator privileges.

.EXAMPLE
  pwsh -NoProfile -File bin/test-windows-packages.ps1 -SelfTest

.EXAMPLE
  pwsh -NoProfile -File bin/test-windows-packages.ps1 -ArtifactsDir build/release/packaging/windows -Arch x64 -TestMsi -RequireFitPerformer
#>
[CmdletBinding(DefaultParameterSetName = "Verify")]
param(
  [Parameter(Mandatory = $true, ParameterSetName = "Verify")]
  [string]$ArtifactsDir,

  [Parameter(Mandatory = $true, ParameterSetName = "Verify")]
  [ValidateSet("x64", "arm64")]
  [string]$Arch,

  [Parameter(ParameterSetName = "Verify")]
  [switch]$TestMsi,

  [Parameter(ParameterSetName = "Verify")]
  [switch]$RequireFitPerformer,

  [Parameter(Mandatory = $true, ParameterSetName = "SelfTest")]
  [switch]$SelfTest
)

$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.IO.Compression.FileSystem

$script:ExpectedSdkFiles = @(
  "bin\cbc.exe",
  "bin\cbc.pdb",
  "bin\couchbase_cxx_client.dll",
  "bin\couchbase_cxx_client.pdb",
  "bin\couchbase_cxx_clientd.dll",
  "bin\couchbase_cxx_clientd.pdb",
  "lib\couchbase_cxx_client.lib",
  "lib\couchbase_cxx_clientd.lib",
  "lib\couchbase_cxx_client_static.lib",
  "lib\couchbase_cxx_client_staticd.lib",
  "lib\cmake\couchbase_cxx_client\couchbase_cxx_client-config.cmake",
  "lib\cmake\couchbase_cxx_client\couchbase_cxx_client-config-version.cmake",
  "lib\cmake\couchbase_cxx_client_static\couchbase_cxx_client_static-config.cmake",
  "lib\cmake\couchbase_cxx_client_static\couchbase_cxx_client_static-config-version.cmake",
  "include\couchbase\cluster.hxx",
  "include\couchbase\export.hxx",
  "include\tao\json.hpp",
  "share\doc\couchbase_cxx_client\LICENSE.txt"
)

function Assert-PathExists([string]$Path, [string]$Label) {
  if (-not (Test-Path -LiteralPath $Path)) {
    throw "Missing expected ${Label}: $Path"
  }
}

function Assert-PathAbsent([string]$Path, [string]$Label) {
  if (Test-Path -LiteralPath $Path) {
    throw "Unexpected ${Label} present: $Path"
  }
}

function Invoke-Native([string]$FilePath, [string[]]$ArgumentList, [string]$Description) {
  Write-Host ">> $Description"
  & $FilePath @ArgumentList
  if ($LASTEXITCODE -ne 0) {
    throw "$Description failed with exit code $LASTEXITCODE"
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

function Assert-DumpbinExportsClean([string[]]$ExportsLines) {
  $symbols = New-Object System.Collections.Generic.List[string]
  foreach ($line in $ExportsLines) {
    if ($line -match '^\s*\d+\s+[0-9A-Fa-f]+\s+[0-9A-Fa-f]+\s+(\S+)') {
      $symbols.Add($matches[1])
    }
  }
  if ($symbols.Count -eq 0) {
    throw "No exported symbols found in DLL dumpbin /exports output"
  }
  $leaks = @($symbols | Where-Object { $_ -notmatch 'couchbase' })
  if ($leaks.Count -gt 0) {
    throw "Found $($leaks.Count) non-couchbase exported symbol(s): $(($leaks | Select-Object -First 10) -join ', ')"
  }
}

function Assert-DumpbinZeroExports([string[]]$ExportsLines, [string]$BinaryName) {
  $symbols = New-Object System.Collections.Generic.List[string]
  foreach ($line in $ExportsLines) {
    if ($line -match '^\s*\d+\s+[0-9A-Fa-f]+\s+[0-9A-Fa-f]+\s+(\S+)') {
      $symbols.Add($matches[1])
    }
  }
  if ($symbols.Count -gt 0) {
    throw "Expected 0 exported symbols in ${BinaryName}, found $($symbols.Count): $(($symbols | Select-Object -First 10) -join ', ')"
  }
}

function Assert-PeVersionInfo([string]$BinaryPath, [bool]$ExpectedIsDebug) {
  $vi = (Get-Item -LiteralPath $BinaryPath).VersionInfo
  if ([string]::IsNullOrWhiteSpace($vi.FileVersion)) {
    throw "PE FileVersion is empty on $BinaryPath"
  }
  if ([string]::IsNullOrWhiteSpace($vi.ProductVersion)) {
    throw "PE ProductVersion is empty on $BinaryPath"
  }
  if ($vi.FileVersionRaw -notmatch '^\d+\.\d+\.\d+\.\d+$') {
    throw "Unexpected PE FileVersionRaw '$($vi.FileVersionRaw)' on $BinaryPath"
  }
  if ($vi.IsDebug -ne $ExpectedIsDebug) {
    throw "PE VersionInfo.IsDebug expected $ExpectedIsDebug on $BinaryPath, got $($vi.IsDebug)"
  }
}

function Assert-DumpbinRsdsClean([string[]]$HeadersLines) {
  $rsdsMatch = $HeadersLines | Select-String -Pattern "Format: RSDS" | Select-Object -First 1
  if (-not $rsdsMatch) {
    throw "Missing RSDS debug directory entry in DLL headers"
  }
  $rsdsLine = $rsdsMatch.Line
  if ($rsdsLine -match "[A-Za-z]:\\") {
    throw "DLL RSDS debug path leaks absolute build-host path: $rsdsLine"
  }
  return $rsdsLine
}

function Test-ExtractedSdkLayout([string]$ExtractRoot) {
  $sdkDirs = @(Get-ChildItem -Path $ExtractRoot -Directory)
  if ($sdkDirs.Count -ne 1) {
    throw "Expected single top-level directory after SDK + PDB overlay extraction, found $($sdkDirs.Count): $($sdkDirs.Name -join ', ')"
  }
  $prefix = $sdkDirs[0].FullName
  foreach ($rel in $script:ExpectedSdkFiles) {
    Assert-PathExists (Join-Path $prefix $rel) "SDK file ($rel)"
  }
  Assert-PathAbsent (Join-Path $prefix "bin\fit_performer.exe") "fit_performer.exe in main SDK ZIP"
  Assert-PathAbsent (Join-Path $prefix "vendored-not-installed") "vendored staging junk dir"
  return $prefix
}

function Test-ExtractedFitLayout([string]$ExtractRoot) {
  $fitDirs = @(Get-ChildItem -Path $ExtractRoot -Directory)
  if ($fitDirs.Count -ne 1) {
    throw "Expected single top-level directory in FIT performer ZIP, found $($fitDirs.Count)"
  }
  $fitRoot = $fitDirs[0].FullName
  Assert-PathExists (Join-Path $fitRoot "bin\fit_performer.exe") "fit_performer.exe"
  Assert-PathExists (Join-Path $fitRoot "share\doc\couchbase_cxx_client_fit_performer\LICENSE.txt") "FIT performer LICENSE.txt"
  Assert-PathAbsent (Join-Path $fitRoot "vendored-not-installed") "vendored staging junk dir in FIT ZIP"
  return $fitRoot
}

function Import-MsvcIfNeeded([string]$TargetArch) {
  if (Get-Command cl.exe -ErrorAction SilentlyContinue) {
    return
  }
  $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
  if (-not (Test-Path -LiteralPath $vswhere)) {
    return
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
  if (-not $vsPath) { return }
  $vcvars = Join-Path $vsPath "VC\Auxiliary\Build\vcvarsall.bat"
  if (-not (Test-Path -LiteralPath $vcvars)) { return }
  $vcvarsArg = Get-VcVarsArchArg -TargetArch $TargetArch
  $envLines = cmd /c "`"$vcvars`" $vcvarsArg >nul && set"
  if ($LASTEXITCODE -ne 0) {
    throw "vcvarsall.bat $vcvarsArg failed with exit code $LASTEXITCODE"
  }
  foreach ($line in $envLines) {
    if ($line -match '^([^=]+)=(.*)$') {
      $name = $matches[1]
      if ($name -in @("PATH", "INCLUDE", "LIB", "LIBPATH", "WindowsSdkDir", "WindowsSDKVersion")) {
        [Environment]::SetEnvironmentVariable($name, $matches[2], "Process")
      }
    }
  }
  $vsNinja = Join-Path $vsPath "Common7\IDE\CommonExtensions\Microsoft\CMake\Ninja"
  if ((Test-Path -LiteralPath $vsNinja) -and ($env:PATH -notlike "*$vsNinja*")) {
    $env:PATH = "$vsNinja;$env:PATH"
  }
  if (Test-Path -LiteralPath "C:\Program Files\CMake\bin\cmake.exe") {
    $env:PATH = "C:\Program Files\CMake\bin;$env:PATH"
  }
}

function New-ExternalConsumerSource([string]$Dir) {
  New-Item -ItemType Directory -Force -Path $Dir | Out-Null

  Set-Content -Path (Join-Path $Dir "CMakeLists.txt") -Encoding UTF8 -Value @'
cmake_minimum_required(VERSION 3.19)
project(couchbase_consumer_smoke LANGUAGES CXX)

option(USE_STATIC "Link couchbase_cxx_client_static instead of shared DLL" OFF)

if(USE_STATIC)
  find_package(couchbase_cxx_client_static 1.6 CONFIG REQUIRED)
  set(CB_TARGET couchbase_cxx_client::couchbase_cxx_client_static)
else()
  find_package(couchbase_cxx_client 1.6 CONFIG REQUIRED)
  set(CB_TARGET couchbase_cxx_client::couchbase_cxx_client)
endif()

add_executable(consumer_smoke main.cxx)
target_compile_features(consumer_smoke PRIVATE cxx_std_17)
if(MSVC)
  target_compile_options(consumer_smoke PRIVATE /W4 /WX)
endif()
target_link_libraries(consumer_smoke PRIVATE ${CB_TARGET})

if(WIN32 AND NOT USE_STATIC)
  add_custom_command(
    TARGET consumer_smoke
    POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E copy_if_different $<TARGET_FILE:${CB_TARGET}> $<TARGET_FILE_DIR:consumer_smoke>)
endif()
'@

  Set-Content -Path (Join-Path $Dir "main.cxx") -Encoding UTF8 -Value @'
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
    tao::json::value{ { "hello", "windows" } });
  auto decoded = couchbase::codec::tao_json_serializer::deserialize<tao::json::value>(json_bytes);
  if (decoded.at("hello").get_string() != "windows") {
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

function Invoke-ConsumerMatrix(
  [string]$ConsumerSrc,
  [string]$WorkDir,
  [string]$PrefixPath,
  [string[]]$Modes = @("Shared", "Static"),
  [string[]]$Configs = @("Release", "Debug")
) {
  foreach ($mode in $Modes) {
    $useStatic = if ($mode -eq "Static") { "ON" } else { "OFF" }
    $bldDir = Join-Path $WorkDir "consumer_$($mode.ToLower())"
    $cmakeArgs = @(
      "-S", $ConsumerSrc,
      "-B", $bldDir,
      "-G", "Ninja Multi-Config",
      "-DCMAKE_CXX_COMPILER=cl",
      "-DUSE_STATIC=$useStatic"
    )
    if ($PrefixPath) {
      $cmakeArgs += "-DCMAKE_PREFIX_PATH=$($PrefixPath -replace '\\', '/')"
    }
    Invoke-Native "cmake" $cmakeArgs "Configure external consumer ($mode, Prefix='$PrefixPath')"

    foreach ($cfg in $Configs) {
      Invoke-Native "cmake" @("--build", $bldDir, "--config", $cfg) "Build external consumer ($mode/$cfg)"
      $exe = Join-Path $bldDir "$cfg\consumer_smoke.exe"
      Write-Host ">> Run external consumer ($mode/$cfg): $exe"
      $out = & $exe 2>&1
      if ($LASTEXITCODE -ne 0 -or ($out -notcontains "CONSUMER_SMOKE_OK")) {
        throw "External consumer ($mode/$cfg) failed: exit=$LASTEXITCODE output=$($out -join '; ')"
      }
      Write-Host "   PASS ($mode/$cfg): $($out -join ' ')"
    }
  }
}

function Assert-Throws([scriptblock]$Action, [string]$Description) {
  $threw = $false
  try {
    & $Action | Out-Null
  } catch {
    $threw = $true
  }
  if (-not $threw) {
    throw "Self-test failed: expected failure for: $Description"
  }
}

function Invoke-SelfTest {
  Write-Host "Running test-windows-packages.ps1 self-test..."
  $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("cxxcbc-test-selftest-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
  try {
    # 1. Positive SDK + PDB overlay layout check.
    $root = Join-Path $tmp "ok\couchbase-cxx-client-1.6.0-windows-x64"
    foreach ($rel in $script:ExpectedSdkFiles) {
      $full = Join-Path $root $rel
      New-Item -ItemType Directory -Force -Path (Split-Path $full -Parent) | Out-Null
      Set-Content -Path $full -Value "fixture"
    }
    $checked = Test-ExtractedSdkLayout -ExtractRoot (Join-Path $tmp "ok")
    if ($checked -ne $root) { throw "Self-test failed: unexpected prefix $checked" }

    # 2. Negative: missing tao header.
    Remove-Item (Join-Path $root "include\tao\json.hpp")
    Assert-Throws { Test-ExtractedSdkLayout -ExtractRoot (Join-Path $tmp "ok") } "missing include/tao/json.hpp"
    Set-Content -Path (Join-Path $root "include\tao\json.hpp") -Value "restored"

    # 3. Negative: leaked vendored-not-installed directory.
    New-Item -ItemType Directory -Force -Path (Join-Path $root "vendored-not-installed") | Out-Null
    Assert-Throws { Test-ExtractedSdkLayout -ExtractRoot (Join-Path $tmp "ok") } "leaked vendored-not-installed"
    Remove-Item -Recurse -Force (Join-Path $root "vendored-not-installed")

    # 4. Negative: leaked fit_performer.exe inside main SDK ZIP.
    Set-Content -Path (Join-Path $root "bin\fit_performer.exe") -Value "leak"
    Assert-Throws { Test-ExtractedSdkLayout -ExtractRoot (Join-Path $tmp "ok") } "leaked fit_performer.exe"
    Remove-Item -Force (Join-Path $root "bin\fit_performer.exe")

    # 5. Negative: mismatched top-level directory from PDB overlay.
    New-Item -ItemType Directory -Force -Path (Join-Path $tmp "ok\couchbase-cxx-client-1.6.0-windows-x64-pdb") | Out-Null
    Assert-Throws { Test-ExtractedSdkLayout -ExtractRoot (Join-Path $tmp "ok") } "mismatched PDB overlay root"

    # 6. FIT performer layout check (positive + negative).
    $fitRoot = Join-Path $tmp "fit\couchbase-cxx-client-1.6.0-windows-x64"
    New-Item -ItemType Directory -Force -Path (Join-Path $fitRoot "bin"), (Join-Path $fitRoot "share\doc\couchbase_cxx_client_fit_performer") | Out-Null
    Set-Content (Join-Path $fitRoot "bin\fit_performer.exe") "fit"
    Set-Content (Join-Path $fitRoot "share\doc\couchbase_cxx_client_fit_performer\LICENSE.txt") "apache"
    Test-ExtractedFitLayout -ExtractRoot (Join-Path $tmp "fit") | Out-Null
    Remove-Item (Join-Path $fitRoot "share\doc\couchbase_cxx_client_fit_performer\LICENSE.txt")
    Assert-Throws { Test-ExtractedFitLayout -ExtractRoot (Join-Path $tmp "fit") } "missing FIT LICENSE.txt"

    # 7. dumpbin export and RSDS guards (including non-couchbase leaks and 0-export guard).
    Assert-DumpbinExportsClean @("          1    0 00012340 ?cluster@couchbase@@...")
    Assert-Throws { Assert-DumpbinExportsClean @("          1    0 00012340 llhttp_init") } "leaked llhttp_ export"
    Assert-Throws { Assert-DumpbinExportsClean @("          1    0 00012340 SSL_new") } "leaked non-couchbase export (SSL_new)"
    Assert-Throws { Assert-DumpbinExportsClean @("  ordinal hint RVA      name", "  Summary") } "empty export table"
    Assert-DumpbinZeroExports @("  Summary") "cbc.exe"
    Assert-Throws { Assert-DumpbinZeroExports @("          1    0 00012340 ?cluster@couchbase@@...") "cbc.exe" } "unexpected export in cbc.exe"
    Assert-DumpbinRsdsClean @("    Format: RSDS, {11111111-2222-3333-4444-555555555555}, 1, couchbase_cxx_client.pdb") | Out-Null
    Assert-Throws { Assert-DumpbinRsdsClean @("    Format: RSDS, {11111111-2222-3333-4444-555555555555}, 1, C:\build\couchbase_cxx_client.pdb") } "absolute build-host RSDS path"
  }
  finally {
    Remove-Item -Recurse -Force -Path $tmp -ErrorAction SilentlyContinue
  }
  Write-Host "PASS: test-windows-packages.ps1 self-test."
}

if ($SelfTest) {
  Invoke-SelfTest
  exit 0
}

Import-MsvcIfNeeded -TargetArch $Arch

$resolvedArtifacts = (Resolve-Path -LiteralPath $ArtifactsDir).Path
Write-Host "Verifying Windows ($Arch) packages in: $resolvedArtifacts"

$sdkZip = Get-ChildItem -Path $resolvedArtifacts -Filter "couchbase-cxx-client-*-windows-$Arch.zip" |
  Where-Object { $_.Name -notmatch "-pdb\.zip$|-fit-performer\.zip$" } |
  Select-Object -First 1
$pdbZip = Get-ChildItem -Path $resolvedArtifacts -Filter "couchbase-cxx-client-*-windows-$Arch-pdb.zip" |
  Select-Object -First 1
$fitZip = Get-ChildItem -Path $resolvedArtifacts -Filter "couchbase-cxx-client-*-windows-$Arch-fit-performer.zip" |
  Select-Object -First 1
$msiPkg = Get-ChildItem -Path $resolvedArtifacts -Filter "couchbase-cxx-client-*-windows-$Arch.msi" |
  Select-Object -First 1
$shaFile = Get-ChildItem -Path $resolvedArtifacts -Filter "couchbase-cxx-client-*-windows-$Arch.sha256.txt" |
  Select-Object -First 1

if (-not $sdkZip) { throw "Main SDK ZIP archive not found in $resolvedArtifacts" }
if (-not $pdbZip) { throw "PDB ZIP archive not found in $resolvedArtifacts" }
if ($RequireFitPerformer -and -not $fitZip) { throw "FIT performer ZIP archive not found in $resolvedArtifacts" }
if ($TestMsi -and -not $msiPkg) { throw "WiX MSI installer not found in $resolvedArtifacts" }

if ($shaFile) {
  Write-Host ">> Verify SHA-256 checksums in $($shaFile.Name)"
  foreach ($line in (Get-Content -LiteralPath $shaFile.FullName)) {
    if ($line -match '^([0-9a-fA-F]{64})\s+(.+)$') {
      $expectedHash = $matches[1].ToLowerInvariant()
      $targetFile = Join-Path $resolvedArtifacts $matches[2].Trim()
      Assert-PathExists $targetFile "Checksummed artifact $($matches[2].Trim())"
      $actualHash = (Get-FileHash -LiteralPath $targetFile -Algorithm SHA256).Hash.ToLowerInvariant()
      if ($actualHash -ne $expectedHash) {
        throw "SHA-256 mismatch for $($matches[2].Trim()): expected $expectedHash, got $actualHash"
      }
    }
  }
  Write-Host "   PASS: All SHA-256 checksums verified."
}

$workRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("cxxcbc-win-pkg-test-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
$consumerSrc = Join-Path $workRoot "consumer_src"
$zipExtract = Join-Path $workRoot "zip_extract"

try {
  New-ExternalConsumerSource -Dir $consumerSrc

  Write-Host "`n=== 1. Verify unpacked ZIP + PDB overlay ==="
  New-Item -ItemType Directory -Force -Path $zipExtract | Out-Null
  [System.IO.Compression.ZipFile]::ExtractToDirectory($sdkZip.FullName, $zipExtract)
  [System.IO.Compression.ZipFile]::ExtractToDirectory($pdbZip.FullName, $zipExtract, $true)

  $prefix = Test-ExtractedSdkLayout -ExtractRoot $zipExtract
  Write-Host "Extracted unified prefix: $prefix"

  Invoke-Native (Join-Path $prefix "bin\cbc.exe") @("version") "Run cbc.exe version"
  Invoke-Native (Join-Path $prefix "bin\cbc.exe") @("version", "--json") "Run cbc.exe version --json"

  Write-Host ">> Verify PE VersionInfo on shipped DLLs and CLI"
  Assert-PeVersionInfo -BinaryPath (Join-Path $prefix "bin\couchbase_cxx_client.dll") -ExpectedIsDebug $false
  Assert-PeVersionInfo -BinaryPath (Join-Path $prefix "bin\couchbase_cxx_clientd.dll") -ExpectedIsDebug $true
  Assert-PeVersionInfo -BinaryPath (Join-Path $prefix "bin\cbc.exe") -ExpectedIsDebug $false
  Write-Host "   PASS: PE VersionInfo verified (FileVersion, ProductVersion, IsDebug) on Release DLL, Debug DLL, and cbc.exe."

  if (Get-Command dumpbin -ErrorAction SilentlyContinue) {
    foreach ($dllName in @("couchbase_cxx_client.dll", "couchbase_cxx_clientd.dll")) {
      $dllPath = Join-Path $prefix "bin\$dllName"
      Write-Host ">> Inspect $dllName exports and PDB RSDS path via dumpbin"
      $exportsOut = & dumpbin /nologo /exports $dllPath
      if ($LASTEXITCODE -ne 0) { throw "dumpbin /exports failed on $dllName" }
      Assert-DumpbinExportsClean -ExportsLines $exportsOut

      $headersOut = & dumpbin /nologo /headers $dllPath
      if ($LASTEXITCODE -ne 0) { throw "dumpbin /headers failed on $dllName" }
      $rsdsLine = Assert-DumpbinRsdsClean -HeadersLines $headersOut
      Write-Host "   RSDS ($dllName): $rsdsLine"
    }

    $cbcPath = Join-Path $prefix "bin\cbc.exe"
    Write-Host ">> Inspect cbc.exe exports and PDB RSDS path via dumpbin"
    $cbcExports = & dumpbin /nologo /exports $cbcPath
    if ($LASTEXITCODE -ne 0) { throw "dumpbin /exports failed on cbc.exe" }
    Assert-DumpbinZeroExports -ExportsLines $cbcExports -BinaryName "cbc.exe"

    $cbcHeaders = & dumpbin /nologo /headers $cbcPath
    if ($LASTEXITCODE -ne 0) { throw "dumpbin /headers failed on cbc.exe" }
    $cbcRsds = Assert-DumpbinRsdsClean -HeadersLines $cbcHeaders
    Write-Host "   RSDS (cbc.exe): $cbcRsds"
  }

  Invoke-ConsumerMatrix -ConsumerSrc $consumerSrc -WorkDir (Join-Path $workRoot "zip_smoke") -PrefixPath $prefix

  if ($fitZip) {
    Write-Host "`n=== 2. Verify separate FIT performer ZIP ==="
    $fitExtract = Join-Path $workRoot "fit_extract"
    New-Item -ItemType Directory -Force -Path $fitExtract | Out-Null
    [System.IO.Compression.ZipFile]::ExtractToDirectory($fitZip.FullName, $fitExtract)
    Test-ExtractedFitLayout -ExtractRoot $fitExtract | Out-Null
    Write-Host "   PASS: fit_performer.exe and license notices present in $($fitZip.Name)"
  }

  if ($TestMsi) {
    Write-Host "`n=== 3. Verify silent WiX MSI install, Registry discovery, and uninstall ==="
    $installLog = Join-Path $workRoot "msi-install.log"
    $uninstallLog = Join-Path $workRoot "msi-uninstall.log"
    $msiDir = "C:\Program Files\Couchbase\couchbase-cxx-client-$Arch"
    $msiRegKey = "HKLM:\Software\Couchbase\couchbase-cxx-client\$Arch"

    $installProc = Start-Process -FilePath "msiexec.exe" -ArgumentList @("/i", "`"$($msiPkg.FullName)`"", "/qn", "/norestart", "/l*v", "`"$installLog`"") -Wait -PassThru
    if ($installProc.ExitCode -ne 0) {
      Get-Content $installLog -Tail 80 | Write-Host
      throw "msiexec silent install failed with exit code $($installProc.ExitCode)"
    }

    try {
      Assert-PathExists (Join-Path $msiDir "bin\couchbase_cxx_client.dll") "MSI installed DLL"
      Assert-PathExists (Join-Path $msiDir "bin\cbc.exe") "MSI installed cbc.exe"
      Assert-PathExists (Join-Path $msiDir "lib\couchbase_cxx_client.lib") "MSI installed import lib"
      Assert-PathExists (Join-Path $msiDir "lib\couchbase_cxx_client_static.lib") "MSI installed static lib"
      Assert-PathExists (Join-Path $msiDir "include\couchbase\cluster.hxx") "MSI installed couchbase header"
      Assert-PathExists (Join-Path $msiDir "include\tao\json.hpp") "MSI installed tao header"
      Assert-PathAbsent (Join-Path $msiDir "bin\fit_performer.exe") "fit_performer.exe on default MSI install"
      Assert-PathAbsent (Join-Path $msiDir "vendored-not-installed") "vendored staging junk dir in MSI install"

      $regShared = Get-ItemProperty -Path "HKLM:\Software\Kitware\CMake\Packages\couchbase_cxx_client" -ErrorAction Stop
      $regStatic = Get-ItemProperty -Path "HKLM:\Software\Kitware\CMake\Packages\couchbase_cxx_client_static" -ErrorAction Stop
      Write-Host "   CMake Registry (shared): $($regShared | Out-String -Stream | Where-Object { $_ -match 'couchbase' })"
      Write-Host "   CMake Registry (static): $($regStatic | Out-String -Stream | Where-Object { $_ -match 'couchbase' })"

      $machineRoot = [Environment]::GetEnvironmentVariable("COUCHBASE_CXX_ROOT", "Machine")
      $machinePath = [Environment]::GetEnvironmentVariable("PATH", "Machine")
      if (-not $machineRoot -or ($machineRoot.TrimEnd('\') -ne $msiDir)) {
        throw "COUCHBASE_CXX_ROOT expected '$msiDir', got '$machineRoot'"
      }
      if ($machinePath -notlike "*$msiDir\bin*") {
        throw "Machine PATH missing '$msiDir\bin': $machinePath"
      }

      $env:PATH = "$machinePath;$env:PATH"
      $cbcCmd = Get-Command cbc.exe -ErrorAction Stop
      if ($cbcCmd.Source -ne (Join-Path $msiDir "bin\cbc.exe")) {
        throw "cbc.exe resolved to unexpected path: $($cbcCmd.Source)"
      }
      Invoke-Native "cbc.exe" @("version") "Run cbc.exe via PATH after MSI install"

      # External consumer build with ZERO -DCMAKE_PREFIX_PATH (pure Windows CMake Package Registry discovery).
      Invoke-ConsumerMatrix -ConsumerSrc $consumerSrc -WorkDir (Join-Path $workRoot "msi_smoke") -PrefixPath ""
    }
    finally {
      Write-Host ">> Running silent MSI uninstall"
      $uninstallProc = Start-Process -FilePath "msiexec.exe" -ArgumentList @("/x", "`"$($msiPkg.FullName)`"", "/qn", "/norestart", "/l*v", "`"$uninstallLog`"") -Wait -PassThru
      if ($uninstallProc.ExitCode -ne 0) {
        Get-Content $uninstallLog -Tail 80 | Write-Host
        throw "msiexec silent uninstall failed with exit code $($uninstallProc.ExitCode)"
      }
    }

    Assert-PathAbsent (Join-Path $msiDir "bin\couchbase_cxx_client.dll") "DLL after MSI uninstall"
    Assert-PathAbsent $msiRegKey "Couchbase install registry key after MSI uninstall"
    Assert-PathAbsent "HKLM:\Software\Kitware\CMake\Packages\couchbase_cxx_client" "shared CMake registry key after MSI uninstall"
    Assert-PathAbsent "HKLM:\Software\Kitware\CMake\Packages\couchbase_cxx_client_static" "static CMake registry key after MSI uninstall"
    $postRoot = [Environment]::GetEnvironmentVariable("COUCHBASE_CXX_ROOT", "Machine")
    $postPath = [Environment]::GetEnvironmentVariable("PATH", "Machine")
    if ($postRoot -and ($postRoot.TrimEnd('\') -eq $msiDir)) {
      throw "COUCHBASE_CXX_ROOT still points to '$msiDir' after MSI uninstall"
    }
    if ($postPath -like "*$msiDir\bin*") {
      throw "Machine PATH still contains '$msiDir\bin' after MSI uninstall"
    }
    Write-Host "   PASS: MSI silent install, Registry auto-discovery, PATH, and clean uninstall verified."
  }

  Write-Host "`nALL WINDOWS PACKAGE VERIFICATION CHECKS PASSED ($Arch)."
}
finally {
  Remove-Item -Recurse -Force -Path $workRoot -ErrorAction SilentlyContinue
}
