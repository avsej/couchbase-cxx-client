# Windows CPack ZIP and WiX v4/v5 MSI packaging configuration.
#
# Included from cmake/Packaging.cmake when WIN32 and COUCHBASE_CXX_CLIENT_WINDOWS_TARGETS=ON.
# Supports both:
#   1. Multi-config generators (Visual Studio, Ninja Multi-Config): build both RelWithDebInfo and
#      Debug in the same build tree, then run packaging_windows_zip / packaging_windows_msi.
#   2. Dual single-config Ninja build trees (e.g. Ninja + sccache): configure the RelWithDebInfo
#      tree with -DCOUCHBASE_CXX_CLIENT_WINDOWS_DEBUG_BUILD_DIR=<path-to-debug-build-dir>.

if(CMAKE_GENERATOR_PLATFORM)
  string(TOLOWER "${CMAKE_GENERATOR_PLATFORM}" _couchbase_win_arch_raw)
else()
  string(TOLOWER "${CMAKE_SYSTEM_PROCESSOR}" _couchbase_win_arch_raw)
endif()

if(_couchbase_win_arch_raw MATCHES "^(arm64|aarch64)$")
  set(COUCHBASE_CXX_CLIENT_WINDOWS_ARCH "arm64")
  set(_couchbase_wix_upgrade_guid "FD9AB664-ED47-4F86-BD4F-1C88787CB458")
  set(COUCHBASE_WIX_ENV_GUID "6B8C17F3-3D4A-4B21-9A0E-5F2B8C3D4E11")
  set(COUCHBASE_WIX_STATIC_REG_GUID "9C4E28A1-7F12-4E65-B31D-4A9E7C2F5B22")
elseif(_couchbase_win_arch_raw MATCHES "^(amd64|x86_64|x64)$")
  set(COUCHBASE_CXX_CLIENT_WINDOWS_ARCH "x64")
  set(_couchbase_wix_upgrade_guid "E380F7CE-4978-42ED-ABF2-A87FDF3594E2")
  set(COUCHBASE_WIX_ENV_GUID "38C58D81-6728-4E8F-AB55-816C68E878FC")
  set(COUCHBASE_WIX_STATIC_REG_GUID "EA69649A-2C00-4EEC-B656-8C3466269096")
else()
  message(FATAL_ERROR "Unsupported Windows target architecture for packaging: '${_couchbase_win_arch_raw}'. "
                      "Expected x64 or arm64.")
endif()

set(COUCHBASE_CXX_CLIENT_WINDOWS_DEBUG_BUILD_DIR
    ""
    CACHE PATH "Optional path to a separate Debug build directory when packaging from single-config Ninja builds")

set(_couchbase_cpack_configs "RelWithDebInfo")
if(_couchbase_is_multi_config)
  set(_couchbase_cpack_configs "RelWithDebInfo;Debug")
elseif(COUCHBASE_CXX_CLIENT_WINDOWS_DEBUG_BUILD_DIR)
  if(NOT EXISTS "${COUCHBASE_CXX_CLIENT_WINDOWS_DEBUG_BUILD_DIR}/cmake_install.cmake")
    message(
      FATAL_ERROR
        "COUCHBASE_CXX_CLIENT_WINDOWS_DEBUG_BUILD_DIR ('${COUCHBASE_CXX_CLIENT_WINDOWS_DEBUG_BUILD_DIR}') "
        "does not contain cmake_install.cmake. Configure and build the Debug tree first.")
  endif()
  set(_couchbase_cpack_configs "RelWithDebInfo;Debug")
  set(CPACK_INSTALL_CMAKE_PROJECTS
      "${PROJECT_BINARY_DIR};${PROJECT_NAME};ALL;/"
      "${COUCHBASE_CXX_CLIENT_WINDOWS_DEBUG_BUILD_DIR};${PROJECT_NAME};ALL;/")
endif()

# Windows Installer Package/@Version requires 4 numeric fields with build <= 65535.
set(_couchbase_msi_build "${COUCHBASE_CXX_CLIENT_WINDOWS_BUILD_NUMBER}")
if(NOT _couchbase_msi_build MATCHES "^[0-9]+$")
  set(_couchbase_msi_build 1)
elseif(_couchbase_msi_build GREATER 65535)
  math(EXPR _couchbase_msi_build "${_couchbase_msi_build} % 65536")
endif()

set(COUCHBASE_CXX_CLIENT_WINDOWS_OUTPUT_DIR "${PROJECT_BINARY_DIR}/packaging/windows")
file(MAKE_DIRECTORY "${COUCHBASE_CXX_CLIENT_WINDOWS_OUTPUT_DIR}")

set(COUCHBASE_CXX_CLIENT_WINDOWS_BASE_NAME
    "couchbase-cxx-client-${COUCHBASE_CXX_CLIENT_SEMVER}-windows-${COUCHBASE_CXX_CLIENT_WINDOWS_ARCH}")

set(CPACK_PACKAGE_NAME "Couchbase C++ SDK (${COUCHBASE_CXX_CLIENT_WINDOWS_ARCH})")
set(CPACK_PACKAGE_VENDOR "Couchbase, Inc.")
set(CPACK_PACKAGE_DESCRIPTION_SUMMARY "Couchbase C++ SDK (precompiled libraries, headers, PDBs, and CLI tools)")
set(CPACK_PACKAGE_HOMEPAGE_URL "https://docs.couchbase.com/cxx-sdk/current/hello-world/overview.html")
set(CPACK_PACKAGE_VERSION_MAJOR "${couchbase_cxx_client_VERSION_MAJOR}")
set(CPACK_PACKAGE_VERSION_MINOR "${couchbase_cxx_client_VERSION_MINOR}")
set(CPACK_PACKAGE_VERSION_PATCH "${couchbase_cxx_client_VERSION_PATCH}")
set(CPACK_PACKAGE_VERSION
    "${couchbase_cxx_client_VERSION_MAJOR}.${couchbase_cxx_client_VERSION_MINOR}.${couchbase_cxx_client_VERSION_PATCH}.${_couchbase_msi_build}"
)
set(CPACK_PACKAGE_INSTALL_DIRECTORY "Couchbase/couchbase-cxx-client-${COUCHBASE_CXX_CLIENT_WINDOWS_ARCH}")
set(CPACK_PACKAGE_FILE_NAME "${COUCHBASE_CXX_CLIENT_WINDOWS_BASE_NAME}")
set(CPACK_PACKAGE_DIRECTORY "${COUCHBASE_CXX_CLIENT_WINDOWS_OUTPUT_DIR}")
set(CPACK_RESOURCE_FILE_LICENSE "${PROJECT_SOURCE_DIR}/LICENSE.txt")

# Component and group definitions shared by CPack ZIP and CPack WIX.
set(CPACK_COMPONENTS_GROUPING ONE_PER_GROUP)

set(_couchbase_cpack_components Runtime Development DebugSymbols Unspecified)
if(COUCHBASE_CXX_CLIENT_BUILD_STATIC)
  list(APPEND _couchbase_cpack_components StaticLibrary)
endif()
if(_couchbase_is_multi_config OR COUCHBASE_CXX_CLIENT_WINDOWS_DEBUG_BUILD_DIR)
  list(APPEND _couchbase_cpack_components DebugRuntime)
  if(COUCHBASE_CXX_CLIENT_BUILD_STATIC)
    list(APPEND _couchbase_cpack_components DebugStaticLibrary)
  endif()
endif()
if(TARGET fit_performer)
  list(APPEND _couchbase_cpack_components FitPerformer)
endif()
set(CPACK_COMPONENTS_ALL ${_couchbase_cpack_components})

# WiX v4/v5 MSI configuration.
set(CPACK_WIX_VERSION 4)
set(CPACK_WIX_ARCHITECTURE "${COUCHBASE_CXX_CLIENT_WINDOWS_ARCH}")
set(CPACK_WIX_INSTALL_SCOPE "perMachine")
set(CPACK_WIX_UPGRADE_GUID "${_couchbase_wix_upgrade_guid}")
set(CPACK_WIX_CMAKE_PACKAGE_REGISTRY "couchbase_cxx_client")
set(CPACK_WIX_CAB_PER_COMPONENT ON)
if(CMAKE_VERSION VERSION_LESS "4.2" AND COUCHBASE_CXX_CLIENT_BUILD_STATIC)
  message(
    WARNING
      "CMake ${CMAKE_VERSION} does not support CPACK_WIX_CAB_PER_COMPONENT (added in CMake 4.2). "
      "packaging_windows_msi with bundled static libraries may hit WiX's 2 GiB single-CAB limit (WIX0296); "
      "upgrade to CMake >= 4.2 for MSI packaging.")
endif()
set(CPACK_WIX_ROOT_FEATURE_TITLE "Couchbase C++ SDK")
set(CPACK_WIX_ROOT_FEATURE_DESCRIPTION
    "Couchbase C++ Client Library, headers, CMake configs, tools, and optional debug/test components.")
set(CPACK_WIX_PROPERTY_ARPURLINFOABOUT "https://docs.couchbase.com/cxx-sdk/current/hello-world/overview.html")
set(CPACK_WIX_PROPERTY_ARPHELPLINK "https://github.com/couchbase/couchbase-cxx-client/issues")
set(CPACK_WIX_PROPERTY_ARPCOMMENTS
    "Couchbase C++ SDK ${COUCHBASE_CXX_CLIENT_SEMVER} (${COUCHBASE_CXX_CLIENT_WINDOWS_ARCH})")

if(COUCHBASE_CXX_CLIENT_BUILD_STATIC)
  set(COUCHBASE_WIX_STATIC_REGISTRY_FRAGMENT
      "  <CPackWiXFragment Id=\"CM_C_StaticLibrary\">\n    <ComponentRef Id=\"CouchbaseStaticCMakeRegistry\" />\n  </CPackWiXFragment>"
  )
else()
  set(COUCHBASE_WIX_STATIC_REGISTRY_FRAGMENT "")
endif()

set(_couchbase_wix_extra "${COUCHBASE_CXX_CLIENT_WINDOWS_OUTPUT_DIR}/wix_extra.wxs")
set(_couchbase_wix_patch "${COUCHBASE_CXX_CLIENT_WINDOWS_OUTPUT_DIR}/wix_patch.xml")
set(_couchbase_cpack_project_config "${COUCHBASE_CXX_CLIENT_WINDOWS_OUTPUT_DIR}/CPackProjectConfig.cmake")

configure_file("${PROJECT_SOURCE_DIR}/cmake/windows/wix_extra.wxs.in" "${_couchbase_wix_extra}" @ONLY)
configure_file("${PROJECT_SOURCE_DIR}/cmake/windows/wix_patch.xml.in" "${_couchbase_wix_patch}" @ONLY)
configure_file("${PROJECT_SOURCE_DIR}/cmake/windows/CPackProjectConfig.cmake.in" "${_couchbase_cpack_project_config}"
               @ONLY)

set(CPACK_WIX_EXTRA_SOURCES "${_couchbase_wix_extra}")
set(CPACK_WIX_PATCH_FILE "${_couchbase_wix_patch}")
set(CPACK_PROJECT_CONFIG_FILE "${_couchbase_cpack_project_config}")

# Disable default TGZ/NSIS generators so include(CPack) only generates Windows targets.
set(CPACK_GENERATOR "ZIP;WIX")
set(CPACK_SOURCE_GENERATOR "")

include(CPack)

cpack_add_component_group(
  sdk
  DISPLAY_NAME "Couchbase C++ SDK"
  DESCRIPTION "Runtime libraries, headers, CMake configs, static libraries, and debug runtime."
  EXPANDED)
cpack_add_component_group(
  pdb
  DISPLAY_NAME "Debug Symbols (PDB)"
  DESCRIPTION "Standalone Windows PDB debug symbol files.")
if(TARGET fit_performer)
  cpack_add_component_group(
    fit_performer
    DISPLAY_NAME "FIT Performer"
    DESCRIPTION "Optional FIT integration-test performer executable.")
endif()

cpack_add_component(
  Runtime
  DISPLAY_NAME "Runtime Libraries and CLI"
  DESCRIPTION "Shared library (couchbase_cxx_client.dll), cbc.exe CLI tool, and third-party license notices."
  REQUIRED
  GROUP sdk)
cpack_add_component(
  Development
  DISPLAY_NAME "Development Headers and CMake Config"
  DESCRIPTION "Public C++ headers, DLL import library, and CMake/pkg-config package files."
  DEPENDS Runtime
  GROUP sdk)
if(COUCHBASE_CXX_CLIENT_BUILD_STATIC)
  cpack_add_component(
    StaticLibrary
    DISPLAY_NAME "Static Library (/MD)"
    DESCRIPTION "Self-contained bundled Release static library (couchbase_cxx_client_static.lib)."
    DEPENDS Development
    GROUP sdk)
endif()
if(_couchbase_is_multi_config OR COUCHBASE_CXX_CLIENT_WINDOWS_DEBUG_BUILD_DIR)
  cpack_add_component(
    DebugRuntime
    DISPLAY_NAME "Debug Runtime Libraries (/MDd)"
    DESCRIPTION "Debug shared library (couchbase_cxx_clientd.dll) and import library (couchbase_cxx_clientd.lib)."
    DEPENDS Development
    GROUP sdk)
  if(COUCHBASE_CXX_CLIENT_BUILD_STATIC)
    cpack_add_component(
      DebugStaticLibrary
      DISPLAY_NAME "Debug Static Library (/MDd)"
      DESCRIPTION "Self-contained bundled Debug static library (couchbase_cxx_client_staticd.lib)."
      DEPENDS StaticLibrary
      GROUP sdk)
  endif()
endif()
# taocpp/json and pegtl install include/tao/**, lib/cmake/{taocpp-json,pegtl}, and share/doc/tao/**
# under CMake's default Unspecified component; bundle it invisibly with the SDK.
cpack_add_component(
  Unspecified
  HIDDEN
  REQUIRED
  GROUP sdk)
cpack_add_component(
  DebugSymbols
  DISPLAY_NAME "PDB Debug Symbols"
  DESCRIPTION "Standalone PDB files for couchbase_cxx_client.dll, couchbase_cxx_clientd.dll, and cbc.exe."
  GROUP pdb)
if(TARGET fit_performer)
  cpack_add_component(
    FitPerformer
    DISPLAY_NAME "FIT Integration Test Performer"
    DESCRIPTION "Optional FIT integration-test performer executable (fit_performer.exe) and license notices."
    DISABLED
    GROUP fit_performer)
endif()

set(_couchbase_win_build_deps)
if(TARGET couchbase_cxx_client)
  list(APPEND _couchbase_win_build_deps couchbase_cxx_client)
endif()
if(TARGET bundling_target)
  list(APPEND _couchbase_win_build_deps bundling_target)
endif()
if(TARGET cbc)
  list(APPEND _couchbase_win_build_deps cbc)
endif()
if(TARGET fit_performer)
  list(APPEND _couchbase_win_build_deps fit_performer)
endif()

add_custom_target(
  packaging_windows_zip
  COMMAND ${CMAKE_CPACK_COMMAND} -G ZIP -C "${_couchbase_cpack_configs}" --config
          "${PROJECT_BINARY_DIR}/CPackConfig.cmake"
  WORKING_DIRECTORY "${PROJECT_BINARY_DIR}"
  DEPENDS ${_couchbase_win_build_deps}
  COMMENT "Building Windows ZIP archives in ${COUCHBASE_CXX_CLIENT_WINDOWS_OUTPUT_DIR}")

find_program(COUCHBASE_WIX_EXECUTABLE NAMES wix PATHS "$ENV{WIX}" PATH_SUFFIXES "bin")
if(COUCHBASE_WIX_EXECUTABLE)
  message(STATUS "Found WiX Toolset: ${COUCHBASE_WIX_EXECUTABLE}")
  add_custom_target(
    packaging_windows_msi
    COMMAND
      ${CMAKE_COMMAND} "-DCPACK_EXECUTABLE=${CMAKE_CPACK_COMMAND}"
      "-DCPACK_CONFIG=${PROJECT_BINARY_DIR}/CPackConfig.cmake" "-DCPACK_CONFIGS=${_couchbase_cpack_configs}"
      "-DOUTPUT_DIR=${COUCHBASE_CXX_CLIENT_WINDOWS_OUTPUT_DIR}" -P
      "${PROJECT_SOURCE_DIR}/cmake/windows/run_wix_cpack.cmake"
    WORKING_DIRECTORY "${PROJECT_BINARY_DIR}"
    DEPENDS ${_couchbase_win_build_deps}
    COMMENT "Building Windows WiX MSI installer in ${COUCHBASE_CXX_CLIENT_WINDOWS_OUTPUT_DIR}")
else()
  message(
    STATUS
      "WiX Toolset ('wix') not found; packaging_windows_zip is available, but packaging_windows_msi "
      "requires WiX v4/v5 (dotnet tool install --global wix && wix extension add --global WixToolset.UI.wixext).")
  add_custom_target(
    packaging_windows_msi
    COMMAND
      ${CMAKE_COMMAND} -E echo
      "ERROR: WiX Toolset ('wix') was not found at configure time. Install WiX v4/v5 with: dotnet tool install --global wix && wix extension add --global WixToolset.UI.wixext, then re-configure."
    COMMAND ${CMAKE_COMMAND} -E false
    COMMENT "WiX Toolset required for packaging_windows_msi")
endif()
