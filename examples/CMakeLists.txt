function(define_example name)
  set(_example_sources "${ARGN}")
  if(NOT _example_sources)
    set(_example_sources "${name}.cxx")
  endif()
  add_executable(${name} ${_example_sources})
  set_project_warnings(${name})
  set_project_options(${name})
  target_include_directories(${name} PUBLIC ${PROJECT_SOURCE_DIR} ${PROJECT_SOURCE_DIR}/private)
  target_include_directories(
    ${name} SYSTEM BEFORE PRIVATE $<BUILD_INTERFACE:$<TARGET_PROPERTY:spdlog::spdlog,INTERFACE_INCLUDE_DIRECTORIES>>
                                  $<BUILD_INTERFACE:$<TARGET_PROPERTY:asio,INTERFACE_INCLUDE_DIRECTORIES>>)
  propagate_public_compile_definitions(${name} spdlog::spdlog asio)
  set(_example_client_library ${couchbase_cxx_client_DEFAULT_LIBRARY})
  if(MSVC AND TARGET couchbase_cxx_client::couchbase_cxx_client)
    # Link examples against the shared DLL on MSVC to verify every public symbol is exported.
    set(_example_client_library couchbase_cxx_client::couchbase_cxx_client)
  endif()
  target_link_libraries(
    ${name} PRIVATE ${CMAKE_THREAD_LIBS_INIT} $<BUILD_INTERFACE:spdlog::spdlog> taocpp::json ${_example_client_library})
  if(WIN32 AND _example_client_library STREQUAL "couchbase_cxx_client::couchbase_cxx_client")
    add_custom_command(
      TARGET ${name}
      POST_BUILD
      COMMAND ${CMAKE_COMMAND} -E copy_if_different $<TARGET_FILE:couchbase_cxx_client::couchbase_cxx_client>
              $<TARGET_FILE_DIR:${name}>)
  endif()
  if(COUCHBASE_CXX_CLIENT_STATIC_BORINGSSL AND MSVC AND NOT COUCHBASE_CXX_CLIENT_PACKAGE_BUILD)
    # Ignore the `LNK4099: PDB ['crypto.pdb'|'ssl.pdb'] was not found` warnings, as we don't (atm) keep track of the
    # *.PDB from the BoringSSL build
    set_target_properties(${name} PROPERTIES LINK_FLAGS "/ignore:4099")
  endif()
endfunction()

define_example(minimal)
define_example(bulk_base_api)
define_example(bulk_transactional_api)
define_example(bulk_transactional_get_replace)
define_example(game_server)
define_example(async_game_server)
define_example(distributed_mutex)

if(WIN32)
  set(_external_circuit_breaker_platform_ui external_circuit_breaker/ui_windows.cxx)
else()
  set(_external_circuit_breaker_platform_ui external_circuit_breaker/ui_unix.cxx)
endif()
define_example(
  external_circuit_breaker
  external_circuit_breaker/main.cxx
  external_circuit_breaker/circuit_breaker.cxx
  external_circuit_breaker/ui.cxx
  ${_external_circuit_breaker_platform_ui}
  external_circuit_breaker/demo_common.cxx
  external_circuit_breaker/demo_healthy_traffic.cxx
  external_circuit_breaker/demo_state_transitions.cxx
  external_circuit_breaker/demo_failed_probe.cxx
  external_circuit_breaker/demo_admin.cxx
  external_circuit_breaker/demo_slow_calls.cxx
  external_circuit_breaker/demo_per_node_isolation.cxx
  external_circuit_breaker/demo_topology_sweep.cxx)

macro(define_asio_example name)
  add_executable(${name} ${name}.cxx)
  set_project_warnings(${name})
  set_project_options(${name})
  target_include_directories(${name} PUBLIC ${PROJECT_SOURCE_DIR} ${PROJECT_SOURCE_DIR}/private)
  target_link_libraries(${name} PRIVATE ${CMAKE_THREAD_LIBS_INIT} asio taocpp::json)
  if(COUCHBASE_CXX_CLIENT_STATIC_BORINGSSL AND MSVC)
    # Ignore the `LNK4099: PDB ['crypto.pdb'|'ssl.pdb'] was not found` warnings, as we don't (atm) keep track of the
    # *.PDB from the BoringSSL build
    set_target_properties(${name} PROPERTIES LINK_FLAGS "/ignore:4099")
  endif()
endmacro()

define_asio_example(channels)
