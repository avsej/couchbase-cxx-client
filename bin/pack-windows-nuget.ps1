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
  Packs precompiled Windows SDK DLLs, headers, PDBs, and MSBuild integration
  into DLL-only native NuGet packages (.nupkg).

.DESCRIPTION
  Produces the Couchbase.CxxClient native NuGet package family directly from
  the canonical Windows CPack ZIP archives (excluding bundled static libraries
  and CLI executables to stay lean and well under NuGet.org's 250 MiB limit):
    - Couchbase.CxxClient.<ver>.nupkg
        Public headers (couchbase/**, tao/**), licenses, README, and MSBuild
        .props/.targets (build/native + buildTransitive/native), depending on
        the packaged runtime architecture package(s).
    - Couchbase.CxxClient.runtime.win-<arch>.<ver>.nupkg
        Release (/MD) and Debug (/MDd) DLLs + DLL import .lib files + MSBuild
        .targets for automatic import-lib linking and post-link DLL copy.
    - Couchbase.CxxClient.runtime.win-<arch>.symbols.<ver>.nupkg (optional)
        Standalone Windows CodeView .pdb debug symbols + MSBuild .targets
        copying matching .pdb files alongside the DLL in $(OutDir).
        (NuGet.org's .snupkg server rejects native Windows CodeView PDBs.)

  Run with -SelfTest to exercise version normalization, nuspec/targets
  generation, static-library exclusion enforcement, and fixture packing
  without requiring compiled SDK binaries.

.EXAMPLE
  pwsh -NoProfile -File bin/pack-windows-nuget.ps1 -SelfTest

.EXAMPLE
  pwsh -NoProfile -File bin/pack-windows-nuget.ps1 `
    -ArtifactsDir release-assets -OutputDir nuget-out
#>
[CmdletBinding(DefaultParameterSetName = "Pack")]
param(
  [Parameter(Mandatory = $true, ParameterSetName = "Pack")]
  [string]$ArtifactsDir,

  [Parameter(ParameterSetName = "Pack")]
  [string]$OutputDir = "",

  [Parameter(ParameterSetName = "Pack")]
  [string]$SourceDir = ".",

  [Parameter(ParameterSetName = "Pack")]
  [string]$Version = "",

  [Parameter(ParameterSetName = "Pack")]
  [int]$MaxPackageSizeMiB = 250,

  [Parameter(ParameterSetName = "Pack")]
  [switch]$SkipSymbols,

  [Parameter(Mandatory = $true, ParameterSetName = "SelfTest")]
  [switch]$SelfTest
)

$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

function ConvertTo-NuGetVersion([string]$RawVersion) {
  if ([string]::IsNullOrWhiteSpace($RawVersion)) {
    throw "Version string must not be empty."
  }
  $v = $RawVersion.Trim()
  $commit = ""
  if ($v -match '^([^+]+)\+(.+)$') {
    $baseVer = $matches[1]
    $meta = $matches[2]
    if ($meta -match '([0-9a-fA-F]{40})$') {
      $commit = $matches[1].ToLowerInvariant()
    }
    # Guard against post-tag snapshots (e.g. 1.6.0+3.42.0123456) collapsing onto
    # the already-released final version 1.6.0 once +metadata is stripped, and
    # keep every dot-separated prerelease identifier SemVer 2.0 compliant (no
    # leading zeros on numeric identifiers; prefix hex commit SHA with 'g').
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
    throw "Normalized NuGet version '$v' (from '$RawVersion') is not valid SemVer 2.0."
  }
  return @{
    NuGetVersion = $v
    CommitSha    = $commit
  }
}

function Find-WindowsZipArtifacts([string]$Dir) {
  if (-not (Test-Path -LiteralPath $Dir)) {
    throw "Artifacts directory does not exist: $Dir"
  }
  $result = @{}
  foreach ($arch in @("x64", "arm64")) {
    $sdkZip = Get-ChildItem -Path $Dir -File -Filter "couchbase-cxx-client-*-windows-$arch.zip" |
      Where-Object { $_.Name -notmatch "-pdb\.zip$|-fit-performer\.zip$" } |
      Select-Object -First 1
    if ($sdkZip) {
      $pdbZip = Get-ChildItem -Path $Dir -File -Filter "couchbase-cxx-client-*-windows-$arch-pdb.zip" |
        Select-Object -First 1
      $verFromName = ""
      if ($sdkZip.Name -match "^couchbase-cxx-client-(.+)-windows-$arch\.zip$") {
        $verFromName = $matches[1]
      }
      $result[$arch] = @{
        Arch       = $arch
        SdkZip     = $sdkZip.FullName
        PdbZip     = if ($pdbZip) { $pdbZip.FullName } else { $null }
        RawVersion = $verFromName
      }
    }
  }
  if ($result.Count -eq 0) {
    throw "No couchbase-cxx-client-*-windows-{x64,arm64}.zip archives found in $Dir"
  }
  return $result
}

function Render-TargetsTemplate(
  [string]$TemplatePath,
  [string]$Arch
) {
  $rid = "win-$Arch"
  $platform = if ($Arch -eq "arm64") { "ARM64" } else { "x64" }
  $importedProp = if ($Arch -eq "arm64") { "CouchbaseCxxRuntimeWinArm64Imported" } else { "CouchbaseCxxRuntimeWinX64Imported" }

  $content = Get-Content -LiteralPath $TemplatePath -Raw
  $content = $content.Replace("@NUGET_RID@", $rid)
  $content = $content.Replace("@MSBUILD_PLATFORM@", $platform)
  $content = $content.Replace("@IMPORTED_PROP@", $importedProp)
  return $content
}

function New-TransitiveShimXml([string]$RelativeFileName) {
  return @"
<?xml version="1.0" encoding="utf-8"?>
<Project ToolsVersion="4.0" xmlns="http://schemas.microsoft.com/developer/msbuild/2003">
  <Import Project="`$(MSBuildThisFileDirectory)..\..\build\native\$RelativeFileName" />
</Project>
"@
}

function Escape-XmlText([string]$Value) {
  return [System.Security.SecurityElement]::Escape($Value)
}

function New-NuspecXml(
  [string]$Id,
  [string]$NuGetVersion,
  [string]$Title,
  [string]$Description,
  [string]$CommitSha,
  [array]$Dependencies,
  [array]$Files
) {
  $commitAttr = if ($CommitSha -and $CommitSha -match '^[0-9a-fA-F]{40}$') {
    " commit=`"$(Escape-XmlText $CommitSha)`""
  } else {
    ""
  }

  $depsBlock = ""
  if ($Dependencies -and $Dependencies.Count -gt 0) {
    $depLines = foreach ($d in $Dependencies) {
      "        <dependency id=`"$(Escape-XmlText $d.Id)`" version=`"$(Escape-XmlText $d.Version)`" />"
    }
    $depsBlock = "`n    <dependencies>`n      <group>`n$($depLines -join "`n")`n      </group>`n    </dependencies>"
  }

  $fileLines = foreach ($f in $Files) {
    "    <file src=`"$(Escape-XmlText $f.Src)`" target=`"$(Escape-XmlText $f.Target)`" />"
  }

  return @"
<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://schemas.microsoft.com/packaging/2013/05/nuspec.xsd">
  <metadata>
    <id>$(Escape-XmlText $Id)</id>
    <version>$(Escape-XmlText $NuGetVersion)</version>
    <title>$(Escape-XmlText $Title)</title>
    <authors>Couchbase, Inc.</authors>
    <owners>Couchbase</owners>
    <requireLicenseAcceptance>false</requireLicenseAcceptance>
    <license type="expression">Apache-2.0</license>
    <readme>README.md</readme>
    <projectUrl>https://docs.couchbase.com/cxx-sdk/current/hello-world/overview.html</projectUrl>
    <repository type="git" url="https://github.com/couchbase/couchbase-cxx-client.git"$commitAttr />
    <description>$(Escape-XmlText $Description)</description>
    <copyright>Copyright (c) Couchbase, Inc.</copyright>
    <tags>couchbase native cpp c++ nosql database sdk windows</tags>$depsBlock
  </metadata>
  <files>
$($fileLines -join "`n")
  </files>
</package>
"@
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
      # Strip the single top-level archive directory (e.g. couchbase-cxx-client-...-windows-x64/).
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

$script:NuGetPackagingLoaded = $false

function Resolve-VsNuGetDir {
  $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
  if (-not (Test-Path -LiteralPath $vswhere)) {
    return $null
  }
  $vsPath = & $vswhere -latest -products * -property installationPath
  if (-not $vsPath) {
    return $null
  }
  $dir = Join-Path $vsPath "Common7\IDE\CommonExtensions\Microsoft\NuGet"
  if (Test-Path -LiteralPath (Join-Path $dir "NuGet.Packaging.dll")) {
    return $dir
  }
  return $null
}

function Invoke-NuGetPack(
  [string]$NuspecPath,
  [string]$BasePath,
  [string]$OutDir,
  [string]$ExpectedNupkgName
) {
  New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
  $expectedPath = Join-Path $OutDir $ExpectedNupkgName
  if (Test-Path -LiteralPath $expectedPath) {
    Remove-Item -LiteralPath $expectedPath -Force
  }

  $nugetExe = Get-Command nuget -ErrorAction SilentlyContinue
  if ($nugetExe) {
    Write-Host ">> Packing $ExpectedNupkgName via nuget.exe"
    & $nugetExe.Source pack $NuspecPath -BasePath $BasePath -OutputDirectory $OutDir -NoDefaultExcludes -NonInteractive | Out-Host
    if ($LASTEXITCODE -ne 0) {
      throw "nuget.exe pack failed for $NuspecPath with exit code $LASTEXITCODE"
    }
    if (-not (Test-Path -LiteralPath $expectedPath)) {
      throw "Expected NuGet package was not created: $expectedPath"
    }
    return $expectedPath
  }

  $vsNuGetDir = Resolve-VsNuGetDir
  if (-not $vsNuGetDir) {
    throw "Neither nuget.exe nor Visual Studio's NuGet.Packaging.dll could be found."
  }

  if (-not $script:NuGetPackagingLoaded) {
    foreach ($dll in @("NuGet.Common.dll", "NuGet.Versioning.dll", "NuGet.Frameworks.dll", "NuGet.Packaging.dll")) {
      Add-Type -Path (Join-Path $vsNuGetDir $dll)
    }
    $script:NuGetPackagingLoaded = $true
  }

  Write-Host ">> Packing $ExpectedNupkgName via NuGet.Packaging.PackageBuilder"
  $nuspecStream = [System.IO.File]::OpenRead($NuspecPath)
  try {
    $builder = [NuGet.Packaging.PackageBuilder]::new($nuspecStream, $BasePath, [Func[string, string]]{ param($k) $null })
  } finally {
    $nuspecStream.Dispose()
  }

  $outStream = [System.IO.File]::Create($expectedPath)
  try {
    $builder.Save($outStream)
  } finally {
    $outStream.Dispose()
  }
  return $expectedPath
}

function Assert-NuGetPackageConstraints(
  [string]$NupkgPath,
  [int]$MaxSizeMiB
) {
  if (-not (Test-Path -LiteralPath $NupkgPath)) {
    throw "NuGet package not found: $NupkgPath"
  }
  $info = Get-Item -LiteralPath $NupkgPath
  $maxBytes = [int64]$MaxSizeMiB * 1024 * 1024
  if ($info.Length -ge $maxBytes) {
    $actualMiB = [math]::Round($info.Length / 1MB, 2)
    throw "NuGet package $($info.Name) ($actualMiB MiB) exceeds NuGet.org limit ($MaxSizeMiB MiB)."
  }

  $archive = [System.IO.Compression.ZipFile]::OpenRead($NupkgPath)
  try {
    $entries = @($archive.Entries | ForEach-Object { $_.FullName -replace '\\', '/' })
    $nuspecEntry = $archive.Entries | Where-Object { $_.FullName -match '^[^/]+\.nuspec$' } | Select-Object -First 1
    if (-not $nuspecEntry) {
      throw "Missing root .nuspec in $($info.Name)"
    }
    $reader = [System.IO.StreamReader]::new($nuspecEntry.Open())
    try {
      [xml]$xml = $reader.ReadToEnd()
      if (-not $xml.package.metadata.id) {
        throw "Invalid .nuspec metadata in $($info.Name)"
      }
    } finally {
      $reader.Dispose()
    }

    $forbiddenPatterns = @(
      'couchbase_cxx_client_static.*\.lib$',
      '\.exe$',
      '(^|/)cbc\.pdb$',
      '(^|/)fit_performer\.pdb$'
    )
    foreach ($entryName in $entries) {
      foreach ($pat in $forbiddenPatterns) {
        if ($entryName -match $pat) {
          throw "Forbidden file '$entryName' found in DLL-only NuGet package $($info.Name) (matched '$pat')."
        }
      }
    }
  } finally {
    $archive.Dispose()
  }
}

function Write-NuGetChecksums(
  [string]$OutDir,
  [string]$NuGetVersion,
  [string[]]$PackagePaths
) {
  $files = if ($PackagePaths -and $PackagePaths.Count -gt 0) {
    @($PackagePaths | ForEach-Object { Get-Item -LiteralPath $_ } | Sort-Object Name)
  } else {
    @(Get-ChildItem -Path $OutDir -File -Filter "*.nupkg" | Sort-Object Name)
  }
  if ($files.Count -eq 0) {
    throw "No .nupkg files found in $OutDir"
  }
  $shaFile = Join-Path $OutDir "Couchbase.CxxClient.$NuGetVersion.nuget.sha256.txt"
  $lines = foreach ($f in $files) {
    $hash = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    "$hash  $($f.Name)"
  }
  Set-Content -Path $shaFile -Value $lines -Encoding ASCII
  return $shaFile
}

function Invoke-PackNuGetFamily(
  [string]$ArtifactsPath,
  [string]$OutPath,
  [string]$RepoRoot,
  [string]$ExplicitVersion,
  [int]$MaxSizeMiB,
  [bool]$IncludeSymbols
) {
  $templatesDir = Join-Path $RepoRoot "cmake\windows\nuget"
  foreach ($req in @(
    "Couchbase.CxxClient.props",
    "Couchbase.CxxClient.targets",
    "Couchbase.CxxClient.runtime.targets.in",
    "Couchbase.CxxClient.runtime.symbols.targets.in",
    "README.md"
  )) {
    $p = Join-Path $templatesDir $req
    if (-not (Test-Path -LiteralPath $p)) {
      throw "Required NuGet template missing: $p"
    }
  }

  $found = Find-WindowsZipArtifacts -Dir $ArtifactsPath
  $arches = @($found.Keys | Sort-Object)

  $rawVer = $ExplicitVersion
  if ([string]::IsNullOrWhiteSpace($rawVer)) {
    $rawVer = $found[$arches[0]].RawVersion
  }
  $verInfo = ConvertTo-NuGetVersion -RawVersion $rawVer
  $nugetVer = $verInfo.NuGetVersion
  $commitSha = $verInfo.CommitSha
  if ([string]::IsNullOrEmpty($commitSha) -and $env:GITHUB_SHA -match '^[0-9a-fA-F]{40}$') {
    $commitSha = $env:GITHUB_SHA.ToLowerInvariant()
  }

  Write-Host "Packing DLL-only Native NuGet packages (version=$nugetVer, architectures=$($arches -join ', '))"

  $stageRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("cxxcbc-nuget-stage-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
  try {
    $produced = New-Object System.Collections.Generic.List[string]
    $runtimeDeps = New-Object System.Collections.Generic.List[hashtable]

    # 1. Pack per-architecture runtime (DLL + import .lib only) and optional symbols (.pdb) packages.
    foreach ($arch in $arches) {
      $info = $found[$arch]
      $rid = "win-$arch"
      $runtimeId = "Couchbase.CxxClient.runtime.$rid"
      $runtimeDeps.Add(@{ Id = $runtimeId; Version = "[$nugetVer]" })

      $rtStage = Join-Path $stageRoot $runtimeId
      $relNative = Join-Path $rtStage "runtimes\$rid\native\release"
      $dbgNative = Join-Path $rtStage "runtimes\$rid\native\debug"
      $rtBuild = Join-Path $rtStage "build\native"
      $rtTrans = Join-Path $rtStage "buildTransitive\native"
      $rtThirdParty = Join-Path $rtStage "share\doc\couchbase_cxx_client\third_party"
      New-Item -ItemType Directory -Force -Path $relNative, $dbgNative, $rtBuild, $rtTrans, $rtThirdParty | Out-Null

      Expand-ZipEntriesSelective -ZipPath $info.SdkZip `
        -PrefixDestinationMap @{
          "share/doc/couchbase_cxx_client/third_party/" = $rtThirdParty
        } `
        -ExactDestinationMap @{
          "bin/couchbase_cxx_client.dll"                = (Join-Path $relNative "couchbase_cxx_client.dll")
          "lib/couchbase_cxx_client.lib"                = (Join-Path $relNative "couchbase_cxx_client.lib")
          "bin/couchbase_cxx_clientd.dll"               = (Join-Path $dbgNative "couchbase_cxx_clientd.dll")
          "lib/couchbase_cxx_clientd.lib"               = (Join-Path $dbgNative "couchbase_cxx_clientd.lib")
          "share/doc/couchbase_cxx_client/LICENSE.txt"  = (Join-Path $rtStage "LICENSE.txt")
        }

      foreach ($mustExist in @(
        (Join-Path $relNative "couchbase_cxx_client.dll"),
        (Join-Path $relNative "couchbase_cxx_client.lib"),
        (Join-Path $dbgNative "couchbase_cxx_clientd.dll"),
        (Join-Path $dbgNative "couchbase_cxx_clientd.lib")
      )) {
        if (-not (Test-Path -LiteralPath $mustExist)) {
          throw "Expected DLL/import library missing after extracting $($info.SdkZip): $mustExist"
        }
      }
      if (-not (Test-Path -LiteralPath (Join-Path $rtStage "LICENSE.txt"))) {
        Copy-Item -LiteralPath (Join-Path $RepoRoot "LICENSE.txt") -Destination (Join-Path $rtStage "LICENSE.txt")
      }
      Copy-Item -LiteralPath (Join-Path $templatesDir "README.md") -Destination (Join-Path $rtStage "README.md")

      $rtTargetsXml = Render-TargetsTemplate -TemplatePath (Join-Path $templatesDir "Couchbase.CxxClient.runtime.targets.in") -Arch $arch
      Set-Content -LiteralPath (Join-Path $rtBuild "$runtimeId.targets") -Value $rtTargetsXml -Encoding UTF8
      Set-Content -LiteralPath (Join-Path $rtTrans "$runtimeId.targets") -Value (New-TransitiveShimXml "$runtimeId.targets") -Encoding UTF8

      $rtNuspec = Join-Path $rtStage "$runtimeId.nuspec"
      $rtNuspecXml = New-NuspecXml `
        -Id $runtimeId `
        -NuGetVersion $nugetVer `
        -Title "Couchbase C++ SDK Native Runtime ($rid)" `
        -Description "Precompiled Couchbase C++ SDK shared libraries (Release /MD and Debug /MDd DLLs and import libraries) for Windows $arch." `
        -CommitSha $commitSha `
        -Dependencies @() `
        -Files @(
          @{ Src = "runtimes\$rid\native\**\*"; Target = "runtimes\$rid\native" },
          @{ Src = "build\native\*"; Target = "build\native" },
          @{ Src = "buildTransitive\native\*"; Target = "buildTransitive\native" },
          @{ Src = "LICENSE.txt"; Target = "" },
          @{ Src = "README.md"; Target = "" },
          @{ Src = "share\doc\couchbase_cxx_client\third_party\**\*"; Target = "share\doc\couchbase_cxx_client\third_party" }
        )
      Set-Content -LiteralPath $rtNuspec -Value $rtNuspecXml -Encoding UTF8

      $rtPkg = Invoke-NuGetPack -NuspecPath $rtNuspec -BasePath $rtStage -OutDir $OutPath -ExpectedNupkgName "$runtimeId.$nugetVer.nupkg"
      Assert-NuGetPackageConstraints -NupkgPath $rtPkg -MaxSizeMiB $MaxSizeMiB
      $produced.Add($rtPkg)

      # Optional companion native symbols package (.pdb).
      if ($IncludeSymbols -and $info.PdbZip) {
        $symId = "$runtimeId.symbols"
        $symStage = Join-Path $stageRoot $symId
        $symRel = Join-Path $symStage "runtimes\$rid\native\release"
        $symDbg = Join-Path $symStage "runtimes\$rid\native\debug"
        $symBuild = Join-Path $symStage "build\native"
        $symTrans = Join-Path $symStage "buildTransitive\native"
        New-Item -ItemType Directory -Force -Path $symRel, $symDbg, $symBuild, $symTrans | Out-Null

        Expand-ZipEntriesSelective -ZipPath $info.PdbZip `
          -PrefixDestinationMap @{} `
          -ExactDestinationMap @{
            "bin/couchbase_cxx_client.pdb"  = (Join-Path $symRel "couchbase_cxx_client.pdb")
            "bin/couchbase_cxx_clientd.pdb" = (Join-Path $symDbg "couchbase_cxx_clientd.pdb")
          }

        foreach ($mustPdb in @(
          (Join-Path $symRel "couchbase_cxx_client.pdb"),
          (Join-Path $symDbg "couchbase_cxx_clientd.pdb")
        )) {
          if (-not (Test-Path -LiteralPath $mustPdb)) {
            throw "Expected PDB missing after extracting $($info.PdbZip): $mustPdb"
          }
        }
        Copy-Item -LiteralPath (Join-Path $rtStage "LICENSE.txt") -Destination (Join-Path $symStage "LICENSE.txt")
        Copy-Item -LiteralPath (Join-Path $templatesDir "README.md") -Destination (Join-Path $symStage "README.md")

        $symTargetsXml = Render-TargetsTemplate -TemplatePath (Join-Path $templatesDir "Couchbase.CxxClient.runtime.symbols.targets.in") -Arch $arch
        Set-Content -LiteralPath (Join-Path $symBuild "$symId.targets") -Value $symTargetsXml -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $symTrans "$symId.targets") -Value (New-TransitiveShimXml "$symId.targets") -Encoding UTF8

        $symNuspec = Join-Path $symStage "$symId.nuspec"
        $symNuspecXml = New-NuspecXml `
          -Id $symId `
          -NuGetVersion $nugetVer `
          -Title "Couchbase C++ SDK Native Debug Symbols ($rid)" `
          -Description "Standalone Windows CodeView PDB debug symbols for Couchbase C++ SDK shared libraries on Windows $arch." `
          -CommitSha $commitSha `
          -Dependencies @(@{ Id = $runtimeId; Version = "[$nugetVer]" }) `
          -Files @(
            @{ Src = "runtimes\$rid\native\**\*"; Target = "runtimes\$rid\native" },
            @{ Src = "build\native\*"; Target = "build\native" },
            @{ Src = "buildTransitive\native\*"; Target = "buildTransitive\native" },
            @{ Src = "LICENSE.txt"; Target = "" },
            @{ Src = "README.md"; Target = "" }
          )
        Set-Content -LiteralPath $symNuspec -Value $symNuspecXml -Encoding UTF8

        $symPkg = Invoke-NuGetPack -NuspecPath $symNuspec -BasePath $symStage -OutDir $OutPath -ExpectedNupkgName "$symId.$nugetVer.nupkg"
        Assert-NuGetPackageConstraints -NupkgPath $symPkg -MaxSizeMiB $MaxSizeMiB
        $produced.Add($symPkg)
      }
    }

    # 2. Pack architecture-independent Couchbase.CxxClient meta-package (headers + MSBuild props/targets).
    $metaId = "Couchbase.CxxClient"
    $metaStage = Join-Path $stageRoot $metaId
    $metaInclude = Join-Path $metaStage "build\native\include"
    $metaBuild = Join-Path $metaStage "build\native"
    $metaTrans = Join-Path $metaStage "buildTransitive\native"
    $metaThirdParty = Join-Path $metaStage "share\doc\couchbase_cxx_client\third_party"
    New-Item -ItemType Directory -Force -Path $metaInclude, $metaBuild, $metaTrans, $metaThirdParty | Out-Null

    $firstZip = $found[$arches[0]].SdkZip
    Expand-ZipEntriesSelective -ZipPath $firstZip `
      -PrefixDestinationMap @{
        "include/"                                    = $metaInclude
        "share/doc/couchbase_cxx_client/third_party/" = $metaThirdParty
      } `
      -ExactDestinationMap @{
        "share/doc/couchbase_cxx_client/LICENSE.txt"  = (Join-Path $metaStage "LICENSE.txt")
      }

    if (-not (Test-Path -LiteralPath (Join-Path $metaInclude "couchbase\cluster.hxx"))) {
      throw "Public headers missing from $firstZip (expected include/couchbase/cluster.hxx)"
    }
    if (-not (Test-Path -LiteralPath (Join-Path $metaStage "LICENSE.txt"))) {
      Copy-Item -LiteralPath (Join-Path $RepoRoot "LICENSE.txt") -Destination (Join-Path $metaStage "LICENSE.txt")
    }
    Copy-Item -LiteralPath (Join-Path $templatesDir "README.md") -Destination (Join-Path $metaStage "README.md")
    Copy-Item -LiteralPath (Join-Path $templatesDir "Couchbase.CxxClient.props") -Destination (Join-Path $metaBuild "Couchbase.CxxClient.props")
    Copy-Item -LiteralPath (Join-Path $templatesDir "Couchbase.CxxClient.targets") -Destination (Join-Path $metaBuild "Couchbase.CxxClient.targets")
    Set-Content -LiteralPath (Join-Path $metaTrans "Couchbase.CxxClient.props") -Value (New-TransitiveShimXml "Couchbase.CxxClient.props") -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $metaTrans "Couchbase.CxxClient.targets") -Value (New-TransitiveShimXml "Couchbase.CxxClient.targets") -Encoding UTF8

    $metaNuspec = Join-Path $metaStage "$metaId.nuspec"
    $metaNuspecXml = New-NuspecXml `
      -Id $metaId `
      -NuGetVersion $nugetVer `
      -Title "Couchbase C++ SDK (Native)" `
      -Description "Precompiled Couchbase C++ SDK for Visual Studio MSBuild (.vcxproj) projects: public C++17 headers, MSBuild .props/.targets integration, and dynamic-CRT (/MD, /MDd) Windows DLL runtimes." `
      -CommitSha $commitSha `
      -Dependencies $runtimeDeps.ToArray() `
      -Files @(
        @{ Src = "build\native\**\*"; Target = "build\native" },
        @{ Src = "buildTransitive\native\*"; Target = "buildTransitive\native" },
        @{ Src = "LICENSE.txt"; Target = "" },
        @{ Src = "README.md"; Target = "" },
        @{ Src = "share\doc\couchbase_cxx_client\third_party\**\*"; Target = "share\doc\couchbase_cxx_client\third_party" }
      )
    Set-Content -LiteralPath $metaNuspec -Value $metaNuspecXml -Encoding UTF8

    $metaPkg = Invoke-NuGetPack -NuspecPath $metaNuspec -BasePath $metaStage -OutDir $OutPath -ExpectedNupkgName "$metaId.$nugetVer.nupkg"
    Assert-NuGetPackageConstraints -NupkgPath $metaPkg -MaxSizeMiB $MaxSizeMiB
    $produced.Add($metaPkg)

    $shaFile = Write-NuGetChecksums -OutDir $OutPath -NuGetVersion $nugetVer -PackagePaths $produced.ToArray()
    Write-Host ""
    Get-Content -LiteralPath $shaFile | Out-Host
    Write-Host ""
    $produced |
      ForEach-Object { Get-Item -LiteralPath $_ } |
      Sort-Object Name |
      Select-Object Name, @{ Name = "MiB"; Expression = { [math]::Round($_.Length / 1MB, 2) } } |
      Format-Table -AutoSize |
      Out-Host
    return ,$produced.ToArray()
  } finally {
    if (Test-Path -LiteralPath $stageRoot) {
      Remove-Item -LiteralPath $stageRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
  }
}

function Invoke-SelfTest {
  Write-Host "Running pack-windows-nuget.ps1 self-test..."

  # 1. Version normalization (including post-tag snapshot collision guard).
  $v1 = ConvertTo-NuGetVersion "1.6.0-dev.508+6.8c01a2ab"
  if ($v1.NuGetVersion -ne "1.6.0-dev.508" -or $v1.CommitSha -ne "") {
    throw "Self-test failed: unexpected dev version parse ($($v1.NuGetVersion), $($v1.CommitSha))"
  }
  $v2 = ConvertTo-NuGetVersion "1.6.0"
  if ($v2.NuGetVersion -ne "1.6.0" -or $v2.CommitSha -ne "") {
    throw "Self-test failed: unexpected release version parse"
  }
  $v3 = ConvertTo-NuGetVersion "1.6.0-rc.1+2.abcdef1234567890abcdef1234567890abcdef12"
  if ($v3.NuGetVersion -ne "1.6.0-rc.1" -or $v3.CommitSha -ne "abcdef1234567890abcdef1234567890abcdef12") {
    throw "Self-test failed: unexpected prerelease version parse"
  }
  $v4 = ConvertTo-NuGetVersion "1.6.0+3.42.abcdef1"
  if ($v4.NuGetVersion -ne "1.6.0-dev.3.42.gabcdef1") {
    throw "Self-test failed: post-tag snapshot normalization mismatch (got '$($v4.NuGetVersion)')"
  }
  $v5 = ConvertTo-NuGetVersion "1.6.0+3.42.0123456"
  if ($v5.NuGetVersion -ne "1.6.0-dev.3.42.g0123456") {
    throw "Self-test failed: leading-zero numeric SHA must be SemVer 2.0 safe (got '$($v5.NuGetVersion)')"
  }
  foreach ($seg in ($v5.NuGetVersion -split '-', 2)[1] -split '\.') {
    if ($seg -match '^0\d+$') {
      throw "Self-test failed: leading-zero numeric prerelease segment '$seg' in '$($v5.NuGetVersion)'"
    }
  }
  $vsNuGetDir = Resolve-VsNuGetDir
  if ($vsNuGetDir -and (Test-Path -LiteralPath (Join-Path $vsNuGetDir "NuGet.Versioning.dll"))) {
    Add-Type -Path (Join-Path $vsNuGetDir "NuGet.Versioning.dll")
    $parsedVer = $null
    if (-not [NuGet.Versioning.NuGetVersion]::TryParse($v5.NuGetVersion, [ref]$parsedVer)) {
      throw "Self-test failed: NuGet.Versioning rejected '$($v5.NuGetVersion)'"
    }
  }

  # 2. Templates render as well-formed XML for both x64 and arm64.
  $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
  $tplDir = Join-Path $repoRoot "cmake\windows\nuget"
  foreach ($staticXml in @("Couchbase.CxxClient.props", "Couchbase.CxxClient.targets")) {
    [xml](Get-Content -LiteralPath (Join-Path $tplDir $staticXml) -Raw) | Out-Null
  }
  $seenTargetNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
  foreach ($arch in @("x64", "arm64")) {
    foreach ($tpl in @("Couchbase.CxxClient.runtime.targets.in", "Couchbase.CxxClient.runtime.symbols.targets.in")) {
      $rendered = Render-TargetsTemplate -TemplatePath (Join-Path $tplDir $tpl) -Arch $arch
      if ($rendered -match '@[A-Z_]+@') {
        throw "Self-test failed: unexpanded placeholder in $tpl for $arch"
      }
      [xml]$doc = $rendered
      foreach ($t in $doc.Project.Target) {
        if (-not $seenTargetNames.Add($t.Name)) {
          throw "Self-test failed: duplicate MSBuild Target Name '$($t.Name)' across runtime architectures ($tpl, $arch)"
        }
      }
    }
  }

  # 3. End-to-end fixture packing with synthetic x64 + arm64 ZIPs (including static .lib and .exe that MUST be excluded).
  $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("cxxcbc-nuget-selftest-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
  try {
    $artDir = Join-Path $tmp "artifacts"
    $outDir = Join-Path $tmp "out"
    New-Item -ItemType Directory -Force -Path $artDir, $outDir | Out-Null

    foreach ($arch in @("x64", "arm64")) {
      $prefixName = "couchbase-cxx-client-1.6.0-dev.1+1.deadbeef-windows-$arch"
      $sdkSrc = Join-Path $tmp "src_$arch\$prefixName"
      New-Item -ItemType Directory -Force -Path `
        (Join-Path $sdkSrc "bin"),
        (Join-Path $sdkSrc "lib"),
        (Join-Path $sdkSrc "include\couchbase"),
        (Join-Path $sdkSrc "include\tao"),
        (Join-Path $sdkSrc "share\doc\couchbase_cxx_client\third_party") | Out-Null
      Set-Content (Join-Path $sdkSrc "bin\couchbase_cxx_client.dll") "dll"
      Set-Content (Join-Path $sdkSrc "bin\couchbase_cxx_clientd.dll") "dlld"
      Set-Content (Join-Path $sdkSrc "bin\cbc.exe") "should-be-excluded"
      Set-Content (Join-Path $sdkSrc "lib\couchbase_cxx_client.lib") "imp"
      Set-Content (Join-Path $sdkSrc "lib\couchbase_cxx_clientd.lib") "impd"
      Set-Content (Join-Path $sdkSrc "lib\couchbase_cxx_client_static.lib") "must-be-excluded"
      Set-Content (Join-Path $sdkSrc "lib\couchbase_cxx_client_staticd.lib") "must-be-excluded"
      Set-Content (Join-Path $sdkSrc "include\couchbase\cluster.hxx") "// header"
      Set-Content (Join-Path $sdkSrc "include\tao\json.hpp") "// tao"
      Set-Content (Join-Path $sdkSrc "share\doc\couchbase_cxx_client\LICENSE.txt") "Apache-2.0"
      Set-Content (Join-Path $sdkSrc "share\doc\couchbase_cxx_client\third_party\NOTICE.txt") "notice"
      [System.IO.Compression.ZipFile]::CreateFromDirectory((Join-Path $tmp "src_$arch"), (Join-Path $artDir "$prefixName.zip"))

      $pdbSrc = Join-Path $tmp "pdb_$arch\$prefixName"
      New-Item -ItemType Directory -Force -Path (Join-Path $pdbSrc "bin") | Out-Null
      Set-Content (Join-Path $pdbSrc "bin\couchbase_cxx_client.pdb") "pdb"
      Set-Content (Join-Path $pdbSrc "bin\couchbase_cxx_clientd.pdb") "pdbd"
      Set-Content (Join-Path $pdbSrc "bin\cbc.pdb") "must-be-excluded"
      [System.IO.Compression.ZipFile]::CreateFromDirectory((Join-Path $tmp "pdb_$arch"), (Join-Path $artDir "$prefixName-pdb.zip"))
    }

    $pkgs = Invoke-PackNuGetFamily `
      -ArtifactsPath $artDir `
      -OutPath $outDir `
      -RepoRoot $repoRoot `
      -ExplicitVersion "" `
      -MaxSizeMiB 250 `
      -IncludeSymbols $true

    if ($pkgs.Count -ne 5) {
      throw "Self-test failed: expected 5 .nupkg files (meta + 2 runtimes + 2 symbols), got $($pkgs.Count)"
    }
    foreach ($p in $pkgs) {
      if (-not ($p -is [string]) -or -not (Test-Path -LiteralPath $p)) {
        throw "Self-test failed: Invoke-PackNuGetFamily returned invalid path '$p'"
      }
    }

    # 4. Negative test: Assert-NuGetPackageConstraints MUST reject a .nupkg containing static .lib.
    $badStage = Join-Path $tmp "bad_pkg"
    New-Item -ItemType Directory -Force -Path (Join-Path $badStage "runtimes\win-x64\native\release") | Out-Null
    Set-Content (Join-Path $badStage "bad.nuspec") '<package><metadata><id>Bad</id></metadata></package>'
    Set-Content (Join-Path $badStage "runtimes\win-x64\native\release\couchbase_cxx_client_static.lib") "bad"
    $badZip = Join-Path $tmp "Bad.1.0.0.nupkg"
    [System.IO.Compression.ZipFile]::CreateFromDirectory($badStage, $badZip)
    $rejected = $false
    try {
      Assert-NuGetPackageConstraints -NupkgPath $badZip -MaxSizeMiB 250
    } catch {
      $rejected = $true
    }
    if (-not $rejected) {
      throw "Self-test failed: Assert-NuGetPackageConstraints must reject static .lib inside .nupkg"
    }
  } finally {
    if (Test-Path -LiteralPath $tmp) {
      Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
  }

  Write-Host "PASS: pack-windows-nuget.ps1 self-test."
}

if ($SelfTest) {
  Invoke-SelfTest
  exit 0
}

$repoRoot = (Resolve-Path -LiteralPath $SourceDir).Path
$artifactsPath = (Resolve-Path -LiteralPath $ArtifactsDir).Path
$outPath = if ([string]::IsNullOrWhiteSpace($OutputDir)) {
  Join-Path $artifactsPath "nuget"
} else {
  $OutputDir
}
New-Item -ItemType Directory -Force -Path $outPath | Out-Null
$outPath = (Resolve-Path -LiteralPath $outPath).Path

Invoke-PackNuGetFamily `
  -ArtifactsPath $artifactsPath `
  -OutPath $outPath `
  -RepoRoot $repoRoot `
  -ExplicitVersion $Version `
  -MaxSizeMiB $MaxPackageSizeMiB `
  -IncludeSymbols (-not $SkipSymbols) | Out-Null
