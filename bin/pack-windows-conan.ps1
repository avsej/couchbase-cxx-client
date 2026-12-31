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
  Exports precompiled Windows SDK binaries into a Conan 2 cache and saves a
  portable Conan 2 package bundle (.tgz) with zero recompilation.

.DESCRIPTION
  Reads the canonical Windows CPack ZIP archives (-windows-<arch>.zip and
  -windows-<arch>-pdb.zip) and runs `conan export-pkg` inside an isolated
  temporary CONAN_HOME for up to four configurations per architecture:
    - shared=True,  build_type=Release (DLL + import .lib + standalone .pdb)
    - shared=True,  build_type=Debug   (Debug DLL + import .lib + standalone .pdb)
    - shared=False, build_type=Release (bundled static .lib)
    - shared=False, build_type=Debug   (bundled Debug static .lib)

  Exports the resulting Conan 2 cache via `conan cache save` to:
    couchbase-cxx-client-<version>-windows-<arch>-conan2.tgz
  alongside a SHA-256 checksum manifest.

  Run with -SelfTest to verify version normalization, MSVC/arch mapping,
  Python syntax of conanfile.py recipes, and staging layout logic without
  invoking Conan or requiring compiled SDK binaries.

.EXAMPLE
  pwsh -NoProfile -File bin/pack-windows-conan.ps1 -SelfTest

.EXAMPLE
  pwsh -NoProfile -File bin/pack-windows-conan.ps1 `
    -ArtifactsDir build/release/packaging/windows `
    -Arch x64 `
    -OutputDir build/release/packaging/conan
#>
[CmdletBinding(DefaultParameterSetName = "Pack")]
param(
  [Parameter(Mandatory = $true, ParameterSetName = "Pack")]
  [string]$ArtifactsDir,

  [Parameter(Mandatory = $true, ParameterSetName = "Pack")]
  [ValidateSet("x64", "arm64")]
  [string]$Arch,

  [Parameter(ParameterSetName = "Pack")]
  [string]$OutputDir = "",

  [Parameter(ParameterSetName = "Pack")]
  [string]$SourceDir = ".",

  [Parameter(ParameterSetName = "Pack")]
  [string]$Version = "",

  [Parameter(ParameterSetName = "Pack")]
  [string]$CompilerVersion = "",

  [Parameter(ParameterSetName = "Pack")]
  [switch]$SharedOnly,

  [Parameter(ParameterSetName = "Pack")]
  [switch]$SkipSymbols,

  [Parameter(ParameterSetName = "Pack")]
  [string]$ConanExe = "conan",

  [Parameter(Mandatory = $true, ParameterSetName = "SelfTest")]
  [switch]$SelfTest
)

$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

function ConvertTo-ConanVersion([string]$RawVersion) {
  if ([string]::IsNullOrWhiteSpace($RawVersion)) {
    throw "Version string must not be empty."
  }
  $v = $RawVersion.Trim()
  if ($v -match '^([^+]+)\+(.+)$') {
    $baseVer = $matches[1]
    $meta = $matches[2]
    if ($baseVer -notmatch '-') {
      $segments = @(($meta -replace '[^0-9A-Za-z.-]', '.') -split '\.' | Where-Object { $_ -ne '' })
      for ($i = 0; $i -lt $segments.Count; $i++) {
        if ($i -eq ($segments.Count - 1) -and $segments[$i] -match '^[0-9a-fA-F]{7,40}$') {
          $segments[$i] = "g$($segments[$i].ToLowerInvariant())"
        } elseif ($segments[$i] -match '^0+\d+$') {
          $segments[$i] = $segments[$i].TrimStart('0')
        }
      }
      $v = "$baseVer-dev.$($segments -join '.')"
    } else {
      $v = $baseVer
    }
  }
  if ($v -notmatch '^\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?$') {
    throw "Normalized Conan version '$v' (from '$RawVersion') is not valid SemVer 2.0."
  }
  return $v
}

function ConvertTo-ConanArch([string]$WinArch) {
  switch ($WinArch) {
    "x64"   { return "x86_64" }
    "arm64" { return "armv8" }
    default { throw "Unsupported Windows architecture: $WinArch" }
  }
}

function ConvertTo-ConanMsvcVersion([string]$MscVer) {
  $v = $MscVer.Trim()
  if ($v -match '^(19\d)\d$') {
    return $matches[1]
  }
  if ($v -match '^19\d$') {
    return $v
  }
  throw "Could not map MSVC version '$MscVer' to a Conan 2 compiler.version (expected e.g. 1944 -> 194 or 194)."
}

function Find-ArchZipArtifacts([string]$Dir, [string]$TargetArch) {
  if (-not (Test-Path -LiteralPath $Dir)) {
    throw "Artifacts directory does not exist: $Dir"
  }
  $sdkZip = Get-ChildItem -Path $Dir -File -Filter "couchbase-cxx-client-*-windows-$TargetArch.zip" |
    Where-Object { $_.Name -notmatch "-pdb\.zip$|-fit-performer\.zip$" } |
    Select-Object -First 1
  if (-not $sdkZip) {
    throw "No couchbase-cxx-client-*-windows-$TargetArch.zip found in $Dir"
  }
  $pdbZip = Get-ChildItem -Path $Dir -File -Filter "couchbase-cxx-client-*-windows-$TargetArch-pdb.zip" |
    Select-Object -First 1
  $rawVer = ""
  if ($sdkZip.Name -match "^couchbase-cxx-client-(.+)-windows-$TargetArch\.zip$") {
    $rawVer = $matches[1]
  }
  return @{
    SdkZip     = $sdkZip.FullName
    PdbZip     = if ($pdbZip) { $pdbZip.FullName } else { $null }
    RawVersion = $rawVer
  }
}

function Expand-ZipEntriesSelective(
  [string]$ZipPath,
  [hashtable]$PrefixDestinationMap,
  [hashtable]$ExactDestinationMap
) {
  $archive = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
  try {
    foreach ($entry in $archive.Entries) {
      if ([string]::IsNullOrEmpty($entry.Name)) {
        continue
      }
      $norm = $entry.FullName -replace '\\', '/'
      $slashIdx = $norm.IndexOf('/')
      if ($slashIdx -lt 0) {
        continue
      }
      $rel = $norm.Substring($slashIdx + 1)

      $destFile = $null
      if ($ExactDestinationMap -and $ExactDestinationMap.ContainsKey($rel)) {
        $destFile = $ExactDestinationMap[$rel]
      } elseif ($PrefixDestinationMap) {
        foreach ($prefix in $PrefixDestinationMap.Keys) {
          if ($rel.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            $suffix = $rel.Substring($prefix.Length) -replace '/', [System.IO.Path]::DirectorySeparatorChar
            $destFile = Join-Path $PrefixDestinationMap[$prefix] $suffix
            break
          }
        }
      }

      if ($destFile) {
        $parent = Split-Path -Parent $destFile
        if (-not (Test-Path -LiteralPath $parent)) {
          New-Item -ItemType Directory -Force -Path $parent | Out-Null
        }
        [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $destFile, $true)
      }
    }
  } finally {
    $archive.Dispose()
  }
}

function Detect-CompilerVersionFromSdkZip(
  [string]$SdkZip,
  [string]$TempRoot
) {
  $probeDir = Join-Path $TempRoot "cbc_probe"
  New-Item -ItemType Directory -Force -Path $probeDir | Out-Null
  $cbcPath = Join-Path $probeDir "cbc.exe"
  Expand-ZipEntriesSelective -ZipPath $SdkZip -PrefixDestinationMap @{} -ExactDestinationMap @{
    "bin/cbc.exe" = $cbcPath
  }
  if (Test-Path -LiteralPath $cbcPath) {
    try {
      $jsonText = (& $cbcPath version --json 2>$null) -join "`n"
      if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($jsonText)) {
        $meta = $jsonText | ConvertFrom-Json
        if ($meta._MSC_VER) {
          $mapped = ConvertTo-ConanMsvcVersion ([string]$meta._MSC_VER)
          Write-Host "Detected compiler.version=$mapped from cbc.exe (_MSC_VER=$($meta._MSC_VER))"
          return $mapped
        }
      }
    } catch {
      Write-Host "Could not execute cbc.exe to detect _MSC_VER: $($_.Exception.Message)"
    }
  }

  throw "Could not determine MSVC compiler.version from cbc.exe inside $SdkZip. Pass -CompilerVersion explicitly (e.g. -CompilerVersion 194) when cross-packing."
}

function Stage-ConanPackageFolder(
  [string]$SdkZip,
  [string]$PdbZip,
  [string]$RepoRoot,
  [string]$StageDir,
  [bool]$IsShared,
  [bool]$IsDebug,
  [bool]$RequireSymbols = $true
) {
  $postfix = if ($IsDebug) { "d" } else { "" }
  $incDir = Join-Path $StageDir "include"
  $libDir = Join-Path $StageDir "lib"
  $licDir = Join-Path $StageDir "licenses"
  $tpDir = Join-Path $licDir "third_party"
  New-Item -ItemType Directory -Force -Path $incDir, $libDir, $licDir, $tpDir | Out-Null

  $exactSdk = @{
    "share/doc/couchbase_cxx_client/LICENSE.txt" = (Join-Path $licDir "LICENSE.txt")
  }
  if ($IsShared) {
    $binDir = Join-Path $StageDir "bin"
    New-Item -ItemType Directory -Force -Path $binDir | Out-Null
    $exactSdk["bin/couchbase_cxx_client$postfix.dll"] = (Join-Path $binDir "couchbase_cxx_client$postfix.dll")
    $exactSdk["lib/couchbase_cxx_client$postfix.lib"] = (Join-Path $libDir "couchbase_cxx_client$postfix.lib")
  } else {
    $exactSdk["lib/couchbase_cxx_client_static$postfix.lib"] = (Join-Path $libDir "couchbase_cxx_client_static$postfix.lib")
  }

  Expand-ZipEntriesSelective -ZipPath $SdkZip `
    -PrefixDestinationMap @{
      "include/"                                    = $incDir
      "share/doc/couchbase_cxx_client/third_party/" = $tpDir
    } `
    -ExactDestinationMap $exactSdk

  if (-not (Test-Path -LiteralPath (Join-Path $licDir "LICENSE.txt"))) {
    Copy-Item -LiteralPath (Join-Path $RepoRoot "LICENSE.txt") -Destination (Join-Path $licDir "LICENSE.txt")
  }

  if ($IsShared) {
    foreach ($req in @(
      (Join-Path $StageDir "bin\couchbase_cxx_client$postfix.dll"),
      (Join-Path $StageDir "lib\couchbase_cxx_client$postfix.lib")
    )) {
      if (-not (Test-Path -LiteralPath $req)) {
        throw "Expected shared artifact missing from ${SdkZip}: $req"
      }
    }
    if ($PdbZip) {
      $pdbDest = Join-Path $StageDir "bin\couchbase_cxx_client$postfix.pdb"
      Expand-ZipEntriesSelective -ZipPath $PdbZip -PrefixDestinationMap @{} -ExactDestinationMap @{
        "bin/couchbase_cxx_client$postfix.pdb" = $pdbDest
      }
      if (-not (Test-Path -LiteralPath $pdbDest)) {
        throw "Expected PDB missing from ${PdbZip}: $pdbDest"
      }
    } elseif ($RequireSymbols) {
      throw "Missing -pdb.zip archive for shared Conan 2 package. Provide couchbase-cxx-client-*-windows-*-pdb.zip or pass -SkipSymbols."
    }
  } else {
    $staticLib = Join-Path $StageDir "lib\couchbase_cxx_client_static$postfix.lib"
    if (-not (Test-Path -LiteralPath $staticLib)) {
      throw "Expected static library missing from ${SdkZip}: $staticLib"
    }
  }
}

function Invoke-ConanChecked([string]$ConanCmd, [string[]]$ArgumentList, [string]$Description) {
  Write-Host ">> $Description"
  & $ConanCmd @ArgumentList | Out-Host
  if ($LASTEXITCODE -ne 0) {
    throw "$Description failed with exit code $LASTEXITCODE"
  }
}

function Invoke-SelfTest {
  Write-Host "Running pack-windows-conan.ps1 self-test..."

  # 1. Version, architecture, and MSVC version mapping.
  if ((ConvertTo-ConanVersion "1.6.0-dev.509+7.529b4a03") -ne "1.6.0-dev.509") {
    throw "Self-test failed: dev version normalization mismatch"
  }
  if ((ConvertTo-ConanVersion "1.6.0") -ne "1.6.0") {
    throw "Self-test failed: release version normalization mismatch"
  }
  if ((ConvertTo-ConanArch "x64") -ne "x86_64" -or (ConvertTo-ConanArch "arm64") -ne "armv8") {
    throw "Self-test failed: architecture mapping mismatch"
  }
  if ((ConvertTo-ConanMsvcVersion "1944") -ne "194" -or (ConvertTo-ConanMsvcVersion "1952") -ne "195" -or (ConvertTo-ConanMsvcVersion "193") -ne "193") {
    throw "Self-test failed: MSVC version mapping mismatch"
  }
  $postTag = ConvertTo-ConanVersion "1.6.0+3.42.abcdef1"
  if ($postTag -ne "1.6.0-dev.3.42.gabcdef1") {
    throw "Self-test failed: post-tag snapshot normalization mismatch (got '$postTag')"
  }
  $leadingZero = ConvertTo-ConanVersion "1.6.0+3.42.0123456"
  if ($leadingZero -ne "1.6.0-dev.3.42.g0123456") {
    throw "Self-test failed: leading-zero numeric SHA must be SemVer 2.0 safe (got '$leadingZero')"
  }
  foreach ($seg in ($leadingZero -split '-', 2)[1] -split '\.') {
    if ($seg -match '^0\d+$') {
      throw "Self-test failed: leading-zero numeric prerelease segment '$seg' in '$leadingZero'"
    }
  }
  $badMsvcRejected = $false
  try { ConvertTo-ConanMsvcVersion "999foo" | Out-Null } catch { $badMsvcRejected = $true }
  if (-not $badMsvcRejected) {
    throw "Self-test failed: invalid MSVC version string must be rejected"
  }

  # 2. Validate Python syntax of both conanfile.py recipes when Python is available.
  $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
  $recipe = Join-Path $repoRoot "cmake\windows\conan\conanfile.py"
  $testRecipe = Join-Path $repoRoot "cmake\windows\conan\test_package\conanfile.py"
  foreach ($f in @($recipe, $testRecipe)) {
    if (-not (Test-Path -LiteralPath $f)) { throw "Self-test failed: missing $f" }
  }
  $py = Get-Command python -ErrorAction SilentlyContinue
  if ($py) {
    $astCheck = 'import ast, sys; [ast.parse(open(p, encoding="utf-8").read(), filename=p) for p in sys.argv[1:]]'
    & $py.Source -B -c $astCheck $recipe $testRecipe | Out-Host
    if ($LASTEXITCODE -ne 0) {
      throw "Self-test failed: Python syntax check failed on Conan recipes"
    }
  }

  # 3. Verify staging layout for shared=True (with PDB) and shared=False (without DLL/PDB).
  $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("cxxcbc-conan-selftest-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
  try {
    $prefix = "couchbase-cxx-client-1.6.0-dev.1+1.deadbeef-windows-x64"
    $sdkSrc = Join-Path $tmp "sdk\$prefix"
    New-Item -ItemType Directory -Force -Path `
      (Join-Path $sdkSrc "bin"),
      (Join-Path $sdkSrc "lib"),
      (Join-Path $sdkSrc "include\couchbase"),
      (Join-Path $sdkSrc "share\doc\couchbase_cxx_client\third_party") | Out-Null
    Set-Content (Join-Path $sdkSrc "bin\couchbase_cxx_client.dll") "dll"
    Set-Content (Join-Path $sdkSrc "bin\couchbase_cxx_clientd.dll") "dlld"
    Set-Content (Join-Path $sdkSrc "lib\couchbase_cxx_client.lib") "imp"
    Set-Content (Join-Path $sdkSrc "lib\couchbase_cxx_clientd.lib") "impd"
    Set-Content (Join-Path $sdkSrc "lib\couchbase_cxx_client_static.lib") "static"
    Set-Content (Join-Path $sdkSrc "lib\couchbase_cxx_client_staticd.lib") "staticd"
    Set-Content (Join-Path $sdkSrc "include\couchbase\cluster.hxx") "// header"
    Set-Content (Join-Path $sdkSrc "share\doc\couchbase_cxx_client\LICENSE.txt") "Apache-2.0"
    Set-Content (Join-Path $sdkSrc "share\doc\couchbase_cxx_client\third_party\NOTICE.txt") "notice"
    $sdkZip = Join-Path $tmp "$prefix.zip"
    [System.IO.Compression.ZipFile]::CreateFromDirectory((Join-Path $tmp "sdk"), $sdkZip)

    $pdbSrc = Join-Path $tmp "pdb\$prefix"
    New-Item -ItemType Directory -Force -Path (Join-Path $pdbSrc "bin") | Out-Null
    Set-Content (Join-Path $pdbSrc "bin\couchbase_cxx_client.pdb") "pdb"
    Set-Content (Join-Path $pdbSrc "bin\couchbase_cxx_clientd.pdb") "pdbd"
    $pdbZip = Join-Path $tmp "$prefix-pdb.zip"
    [System.IO.Compression.ZipFile]::CreateFromDirectory((Join-Path $tmp "pdb"), $pdbZip)

    $shStage = Join-Path $tmp "stage_shared_dbg"
    Stage-ConanPackageFolder -SdkZip $sdkZip -PdbZip $pdbZip -RepoRoot $repoRoot -StageDir $shStage -IsShared $true -IsDebug $true
    foreach ($expected in @("bin\couchbase_cxx_clientd.dll", "bin\couchbase_cxx_clientd.pdb", "lib\couchbase_cxx_clientd.lib", "include\couchbase\cluster.hxx", "licenses\LICENSE.txt")) {
      if (-not (Test-Path (Join-Path $shStage $expected))) {
        throw "Self-test failed: missing staged shared file $expected"
      }
    }
    if (Test-Path (Join-Path $shStage "lib\couchbase_cxx_client_staticd.lib")) {
      throw "Self-test failed: shared stage must not contain static .lib"
    }

    $stStage = Join-Path $tmp "stage_static_rel"
    Stage-ConanPackageFolder -SdkZip $sdkZip -PdbZip $pdbZip -RepoRoot $repoRoot -StageDir $stStage -IsShared $false -IsDebug $false
    if (-not (Test-Path (Join-Path $stStage "lib\couchbase_cxx_client_static.lib"))) {
      throw "Self-test failed: missing staged static .lib"
    }
    if (Test-Path (Join-Path $stStage "bin")) {
      throw "Self-test failed: static stage must not contain bin/ DLLs"
    }

    # Missing -pdb.zip must fail closed unless RequireSymbols is false (-SkipSymbols).
    $missingPdbRejected = $false
    try {
      Stage-ConanPackageFolder -SdkZip $sdkZip -PdbZip $null -RepoRoot $repoRoot -StageDir (Join-Path $tmp "stage_no_pdb") -IsShared $true -IsDebug $false -RequireSymbols $true
    } catch {
      $missingPdbRejected = $true
    }
    if (-not $missingPdbRejected) {
      throw "Self-test failed: missing -pdb.zip must fail closed when RequireSymbols is true"
    }
    Stage-ConanPackageFolder -SdkZip $sdkZip -PdbZip $null -RepoRoot $repoRoot -StageDir (Join-Path $tmp "stage_skip_pdb") -IsShared $true -IsDebug $false -RequireSymbols $false
  } finally {
    if (Test-Path -LiteralPath $tmp) {
      Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
  }

  Write-Host "PASS: pack-windows-conan.ps1 self-test."
}

if ($SelfTest) {
  Invoke-SelfTest
  exit 0
}

$repoRoot = (Resolve-Path -LiteralPath $SourceDir).Path
$artifactsPath = (Resolve-Path -LiteralPath $ArtifactsDir).Path
$outPath = if ([string]::IsNullOrWhiteSpace($OutputDir)) {
  Join-Path $artifactsPath "conan"
} else {
  $OutputDir
}
New-Item -ItemType Directory -Force -Path $outPath | Out-Null
$outPath = (Resolve-Path -LiteralPath $outPath).Path

$recipeDir = Join-Path $repoRoot "cmake\windows\conan"
if (-not (Test-Path -LiteralPath (Join-Path $recipeDir "conanfile.py"))) {
  throw "Conan recipe not found at $recipeDir\conanfile.py"
}

$found = Find-ArchZipArtifacts -Dir $artifactsPath -TargetArch $Arch
$rawVer = if (-not [string]::IsNullOrWhiteSpace($Version)) { $Version } else { $found.RawVersion }
$conanVer = ConvertTo-ConanVersion -RawVersion $rawVer
$conanArch = ConvertTo-ConanArch -WinArch $Arch

$workRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("cxxcbc-conan-pack-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
$prevConanHome = $env:CONAN_HOME
try {
  $conanHome = Join-Path $workRoot "conan_home"
  New-Item -ItemType Directory -Force -Path $conanHome | Out-Null
  $env:CONAN_HOME = $conanHome

  Invoke-ConanChecked $ConanExe @("--version") "Check Conan version"
  Invoke-ConanChecked $ConanExe @("profile", "detect", "--force") "Initialize isolated Conan 2 default profile"

  $msvcVer = if (-not [string]::IsNullOrWhiteSpace($CompilerVersion)) {
    ConvertTo-ConanMsvcVersion $CompilerVersion
  } else {
    Detect-CompilerVersionFromSdkZip -SdkZip $found.SdkZip -TempRoot $workRoot
  }

  $configs = @(
    @{ Shared = $true;  BuildType = "Release"; RuntimeType = "Release" },
    @{ Shared = $true;  BuildType = "Debug";   RuntimeType = "Debug" }
  )
  if (-not $SharedOnly) {
    $configs += @(
      @{ Shared = $false; BuildType = "Release"; RuntimeType = "Release" },
      @{ Shared = $false; BuildType = "Debug";   RuntimeType = "Debug" }
    )
  }

  Write-Host "Exporting prebuilt Conan 2 packages: couchbase_cxx_client/$conanVer (arch=$conanArch, msvc=$msvcVer, configs=$($configs.Count))"

  foreach ($cfg in $configs) {
    $isShared = [bool]$cfg.Shared
    $bt = $cfg.BuildType
    $rt = $cfg.RuntimeType
    $sharedStr = if ($isShared) { "True" } else { "False" }
    $label = "$(if ($isShared) { 'shared' } else { 'static' })_$($bt.ToLowerInvariant())"
    $stageDir = Join-Path $workRoot "stage_$label"

    Stage-ConanPackageFolder `
      -SdkZip $found.SdkZip `
      -PdbZip $found.PdbZip `
      -RepoRoot $repoRoot `
      -StageDir $stageDir `
      -IsShared $isShared `
      -IsDebug ($bt -eq "Debug") `
      -RequireSymbols (-not $SkipSymbols)

    Invoke-ConanChecked $ConanExe @(
      "export-pkg", $recipeDir,
      "--version=$conanVer",
      "-of", $stageDir,
      "-tf", "",
      "-s", "os=Windows",
      "-s", "arch=$conanArch",
      "-s", "compiler=msvc",
      "-s", "compiler.version=$msvcVer",
      "-s", "compiler.runtime=dynamic",
      "-s", "compiler.runtime_type=$rt",
      "-s", "compiler.cppstd=17",
      "-s", "build_type=$bt",
      "-o", "couchbase_cxx_client/*:shared=$sharedStr"
    ) "conan export-pkg ($label)"

    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
  }

  Invoke-ConanChecked $ConanExe @("list", "couchbase_cxx_client/${conanVer}:*") "List exported Conan 2 packages"

  $bundleName = "couchbase-cxx-client-$conanVer-windows-$Arch-conan2.tgz"
  $bundlePath = Join-Path $outPath $bundleName
  if (Test-Path -LiteralPath $bundlePath) {
    Remove-Item -LiteralPath $bundlePath -Force
  }
  Invoke-ConanChecked $ConanExe @("cache", "save", "couchbase_cxx_client/${conanVer}:*", "--file", $bundlePath) "Save portable Conan 2 cache bundle ($bundleName)"

  $hash = (Get-FileHash -LiteralPath $bundlePath -Algorithm SHA256).Hash.ToLowerInvariant()
  $shaFile = Join-Path $outPath "couchbase-cxx-client-$conanVer-windows-$Arch-conan2.sha256.txt"
  Set-Content -LiteralPath $shaFile -Value "$hash  $bundleName" -Encoding ASCII

  $sizeMiB = [math]::Round((Get-Item -LiteralPath $bundlePath).Length / 1MB, 2)
  Write-Host "`nGenerated $bundleName ($sizeMiB MiB)"
  Get-Content -LiteralPath $shaFile | Out-Host
} finally {
  $env:CONAN_HOME = $prevConanHome
  if (Test-Path -LiteralPath $workRoot) {
    Remove-Item -LiteralPath $workRoot -Recurse -Force -ErrorAction SilentlyContinue
  }
}
