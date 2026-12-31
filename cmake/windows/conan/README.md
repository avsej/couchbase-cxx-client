# Couchbase C++ SDK — Prebuilt Windows Conan 2 Packaging

This directory contains the Conan 2 recipe (`conanfile.py`) and `test_package/`
for distributing precompiled Windows `x86_64` and `armv8` binaries (with bundled
BoringSSL, `couchbase2`, OpenTelemetry, public headers, and standalone Windows
CodeView `.pdb` symbols) via a Couchbase Conan 2 remote or portable Conan 2
cache bundle (`conan cache save` / `conan cache restore`).

## Exporting Prebuilt Binaries (Zero Recompilation)

```powershell
pwsh -NoProfile -File bin/pack-windows-conan.ps1 `
  -ArtifactsDir build/release/packaging/windows `
  -Arch x64 `
  -OutputDir build/release/packaging/conan
```

This exports up to four binary configurations per architecture via
`conan export-pkg` into an isolated Conan cache and saves a portable `.tgz`
bundle (`couchbase-cxx-client-<version>-windows-<arch>-conan2.tgz`):

- `shared=True`, `build_type=Release` (`couchbase_cxx_client.dll`, `.lib`, `.pdb`)
- `shared=True`, `build_type=Debug` (`couchbase_cxx_clientd.dll`, `d.lib`, `d.pdb`)
- `shared=False`, `build_type=Release` (`couchbase_cxx_client_static.lib`)
- `shared=False`, `build_type=Debug` (`couchbase_cxx_client_staticd.lib`)

## Consuming with Zero Local Compilation

Restore the portable cache bundle (or add the Couchbase Conan 2 remote once
published):

```powershell
conan cache restore couchbase-cxx-client-1.6.0-windows-x64-conan2.tgz

# CMake consumer (CMakeDeps + CMakeToolchain + VirtualRunEnv):
conan install --requires="couchbase_cxx_client/1.6.0" `
  -g CMakeDeps -g CMakeToolchain -g VirtualRunEnv `
  -s build_type=Release -s compiler.cppstd=17 -o "couchbase_cxx_client/*:shared=True" `
  --build=never

# Visual Studio MSBuild consumer (MSBuildDeps + VirtualRunEnv):
conan install --requires="couchbase_cxx_client/1.6.0" `
  -g MSBuildDeps -g VirtualRunEnv `
  -s build_type=Release -s compiler.cppstd=17 -o "couchbase_cxx_client/*:shared=True" `
  --build=never
```

## Upstream `conan-center-index` Alignment

Once `1.6.0` is tagged, the upstream `conan-io/conan-center-index` recipe
(`recipes/couchbase_cxx_client/all/conanfile.py`) can be updated to enable
`shared=True` on Windows now that `COUCHBASE_CXX_EXPORT` exports all public
symbols:

1. Remove the `if self.settings.os == "Windows": del self.options.shared` block.
2. Add the Windows Debug `d` library postfix in `package_info()`.
3. Append `COUCHBASE_CXX_CLIENT_STATIC` to `cpp_info.defines` and Windows system
   libraries (`iphlpapi`, `ws2_32`, `crypt32`, `advapi32`, `bcrypt`, `mswsock`,
   `dbghelp`) when `shared=False`.
4. Keep ConanCenter's unbundled dependency policy and `.pdb` removal separate
   from this full-featured prebuilt recipe.
