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

import os

from conan import ConanFile
from conan.errors import ConanInvalidConfiguration
from conan.tools.build import check_min_cppstd
from conan.tools.files import copy

required_conan_version = ">=2.0.9"


class CouchbaseCxxClientConan(ConanFile):
    """Conan 2 recipe for precompiled Windows Couchbase C++ SDK packages.

    Exported via ``conan export-pkg`` from the canonical dual-configuration
    Windows CPack archives with bundled BoringSSL, couchbase2 (gRPC/Protobuf),
    OpenTelemetry, headers, and standalone Windows CodeView ``.pdb`` symbols so
    consumers install prebuilt binaries with zero local SDK recompilation.
    """

    name = "couchbase_cxx_client"
    description = "Couchbase C++ SDK (precompiled Windows binaries with headers and PDBs)"
    license = "Apache-2.0"
    url = "https://github.com/couchbase/couchbase-cxx-client"
    homepage = "https://docs.couchbase.com/cxx-sdk/current/hello-world/overview.html"
    topics = ("couchbase", "database", "nosql", "sdk", "prebuilt", "windows")
    package_type = "library"

    settings = "os", "arch", "compiler", "build_type"
    options = {
        "shared": [True, False],
    }
    default_options = {
        "shared": True,
    }

    def validate(self):
        if self.settings.os != "Windows":
            raise ConanInvalidConfiguration(
                "This prebuilt Conan 2 recipe packages Windows binaries only."
            )
        if str(self.settings.arch) not in ("x86_64", "armv8"):
            raise ConanInvalidConfiguration(
                f"Unsupported Windows architecture '{self.settings.arch}'. "
                "Supported architectures: x86_64, armv8."
            )
        if self.settings.compiler != "msvc":
            raise ConanInvalidConfiguration(
                f"Precompiled Windows packages require compiler=msvc (got '{self.settings.compiler}')."
            )
        if str(self.settings.get_safe("compiler.runtime")) != "dynamic":
            raise ConanInvalidConfiguration(
                "Precompiled Windows binaries require compiler.runtime=dynamic (/MD or /MDd). "
                "Static CRT (/MT or /MTd) is not supported."
            )
        build_type = str(self.settings.build_type)
        runtime_type = str(self.settings.get_safe("compiler.runtime_type") or "")
        if build_type == "Debug" and runtime_type == "Release":
            raise ConanInvalidConfiguration(
                "CRT mismatch: build_type=Debug requires compiler.runtime_type=Debug (/MDd)."
            )
        if build_type != "Debug" and runtime_type == "Debug":
            raise ConanInvalidConfiguration(
                f"CRT mismatch: build_type={build_type} requires compiler.runtime_type=Release (/MD)."
            )
        if self.settings.get_safe("compiler.cppstd"):
            check_min_cppstd(self, 17)

    def package_id(self):
        # MSVC v14x binaries are ABI-compatible across C++17/20/23 and minor updates.
        self.info.settings.rm_safe("compiler.cppstd")
        self.info.settings.rm_safe("compiler.update")

    def compatibility(self):
        # Release packages are built as RelWithDebInfo (/MD + standalone PDB),
        # so RelWithDebInfo and MinSizeRel consumers can reuse the Release binary.
        # MSVC v14x maintains forward ABI compatibility: newer linkers (e.g.
        # v145 / 195) can link binaries built by older v143 toolsets (194, 193).
        compat = []
        build_type = str(self.settings.build_type)
        bt_candidates = [build_type]
        if build_type in ("RelWithDebInfo", "MinSizeRel"):
            bt_candidates.append("Release")

        compiler_ver = str(self.settings.get_safe("compiler.version") or "")
        ver_candidates = [compiler_ver] if compiler_ver else []
        if compiler_ver == "195":
            ver_candidates.extend(["194", "193"])
        elif compiler_ver == "194":
            ver_candidates.append("193")

        for bt in bt_candidates:
            for ver in ver_candidates:
                if bt == build_type and ver == compiler_ver:
                    continue
                entry = []
                if bt != build_type:
                    entry.append(("build_type", bt))
                if ver != compiler_ver:
                    entry.append(("compiler.version", ver))
                if entry:
                    compat.append({"settings": entry})
        return compat

    def layout(self):
        # When invoked via `conan export-pkg ... -of <stage_dir>`, self.build_folder
        # points directly to <stage_dir>.
        self.folders.build = "."

    def build(self):
        raise ConanInvalidConfiguration(
            "couchbase_cxx_client is distributed as prebuilt Windows binaries only via this recipe; "
            "building from source with --build=missing is not supported."
        )

    def package(self):
        src = self.build_folder or self.source_folder
        copied_inc = copy(self, "*", src=os.path.join(src, "include"), dst=os.path.join(self.package_folder, "include"))
        copied_lib = copy(self, "*", src=os.path.join(src, "lib"), dst=os.path.join(self.package_folder, "lib"))
        if not copied_inc or not copied_lib:
            raise ConanInvalidConfiguration(
                f"Prebuilt binaries/headers were not found in '{src}'. "
                "Export prebuilt binaries via bin/pack-windows-conan.ps1 (conan export-pkg)."
            )
        if os.path.isdir(os.path.join(src, "bin")):
            copy(self, "*", src=os.path.join(src, "bin"), dst=os.path.join(self.package_folder, "bin"))
        if os.path.isdir(os.path.join(src, "licenses")):
            copy(self, "*", src=os.path.join(src, "licenses"), dst=os.path.join(self.package_folder, "licenses"))

    def package_info(self):
        self.cpp_info.set_property("cmake_file_name", "couchbase_cxx_client")
        self.cpp_info.set_property("cmake_target_name", "couchbase_cxx_client::couchbase_cxx_client")
        self.cpp_info.set_property("pkg_config_name", "couchbase_cxx_client")

        is_debug = (
            str(self.settings.build_type) == "Debug"
            or str(self.settings.get_safe("compiler.runtime_type")) == "Debug"
        )
        postfix = "d" if is_debug else ""

        self.cpp_info.includedirs = ["include"]
        self.cpp_info.libdirs = ["lib"]

        if self.options.shared:
            self.cpp_info.libs = [f"couchbase_cxx_client{postfix}"]
            self.cpp_info.bindirs = ["bin"]
        else:
            self.cpp_info.libs = [f"couchbase_cxx_client_static{postfix}"]
            self.cpp_info.defines = ["COUCHBASE_CXX_CLIENT_STATIC"]
            self.cpp_info.system_libs = ["iphlpapi", "ws2_32", "crypt32", "advapi32", "bcrypt", "mswsock", "dbghelp"]
            self.cpp_info.bindirs = []
