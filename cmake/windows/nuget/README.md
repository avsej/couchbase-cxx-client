# Couchbase C++ SDK (Native NuGet)

Precompiled Windows shared libraries (`couchbase_cxx_client.dll` / `couchbase_cxx_clientd.dll`),
DLL import libraries, public C++17 headers, and MSBuild `.props`/`.targets` integration for
Visual Studio `.vcxproj` projects.

## Packages

- **`Couchbase.CxxClient`** — Public C++ headers (`couchbase/*.hxx`, `tao/*.hpp`) and MSBuild
  integration; depends on the architecture runtime packages below.
- **`Couchbase.CxxClient.runtime.win-x64`** — Prebuilt `x64` Release (`/MD`) and Debug (`/MDd`)
  DLLs and import libraries.
- **`Couchbase.CxxClient.runtime.win-arm64`** — Prebuilt `ARM64` Release (`/MD`) and Debug (`/MDd`)
  DLLs and import libraries.
- **`Couchbase.CxxClient.runtime.win-x64.symbols`** / **`Couchbase.CxxClient.runtime.win-arm64.symbols`**
  — Optional standalone Windows CodeView `.pdb` debug symbols copied automatically alongside the
  DLL in `$(OutDir)`.

## Requirements

- Visual Studio 2022 (`v143`) or newer (`v145` / Visual Studio 2026)
- C++17 or newer (`/std:c++17`)
- Dynamic MSVC runtime library: `/MD` (`MultiThreadedDLL`) for Release configurations or `/MDd`
  (`MultiThreadedDebugDLL`) for Debug configurations (static `/MT` is not supported)
- Target platform: `x64` or `ARM64`

## Usage

Install **`Couchbase.CxxClient`** via Visual Studio NuGet Package Manager (`packages.config`) or
`<PackageReference Include="Couchbase.CxxClient" Version="..." />` (with
`<EnableNativePackageReferenceSupport>true</EnableNativePackageReferenceSupport>`).

Headers, Debug/Release import libraries, and post-link DLL copy to `$(OutDir)` are configured
automatically. To enable source-level stepping into SDK frames in the Visual Studio debugger,
also install the matching `Couchbase.CxxClient.runtime.win-<arch>.symbols` package.

For custom configuration names where `UseDebugLibraries` is not set, override runtime selection
with `<CouchbaseCxxUseDebugRuntime>true</CouchbaseCxxUseDebugRuntime>` (or `false`).

## Documentation & License

- Documentation: https://docs.couchbase.com/cxx-sdk/current/hello-world/overview.html
- Source & Issues: https://github.com/couchbase/couchbase-cxx-client
- License: Apache-2.0 (third-party notices included under `share/doc/couchbase_cxx_client/third_party/`)
