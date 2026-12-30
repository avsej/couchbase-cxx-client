# Runs CPack WIX in a short staging directory to avoid Windows MAX_PATH (260-char)
# failures in wixnative.exe CAB creation when the build tree lives under a deep path.
#
# Expected -D arguments:
#   CPACK_EXECUTABLE  - path to cpack.exe
#   CPACK_CONFIG      - path to CPackConfig.cmake
#   CPACK_CONFIGS     - semicolon-separated configuration list (e.g. "RelWithDebInfo;Debug")
#   OUTPUT_DIR        - destination directory for the generated .msi

string(RANDOM LENGTH 6 ALPHABET 0123456789abcdef _wix_rand)
if(DEFINED ENV{RUNNER_TEMP} AND NOT "$ENV{RUNNER_TEMP}" STREQUAL "")
  file(TO_CMAKE_PATH "$ENV{RUNNER_TEMP}/cbw_${_wix_rand}" _wix_stage)
elseif(DEFINED ENV{TEMP} AND NOT "$ENV{TEMP}" STREQUAL "")
  file(TO_CMAKE_PATH "$ENV{TEMP}/cbw_${_wix_rand}" _wix_stage)
else()
  set(_wix_stage "${OUTPUT_DIR}/w_${_wix_rand}")
endif()

file(REMOVE_RECURSE "${_wix_stage}")
file(MAKE_DIRECTORY "${_wix_stage}")

execute_process(
  COMMAND "${CPACK_EXECUTABLE}" -G WIX -C "${CPACK_CONFIGS}" -B "${_wix_stage}" --config "${CPACK_CONFIG}"
  RESULT_VARIABLE _cpack_rc)

if(NOT _cpack_rc EQUAL 0)
  file(GLOB_RECURSE _wix_logs "${_wix_stage}/wix.log")
  foreach(_log IN LISTS _wix_logs)
    file(READ "${_log}" _log_content)
    message(STATUS "=== ${_log} ===\n${_log_content}")
  endforeach()
  file(REMOVE_RECURSE "${_wix_stage}")
  message(FATAL_ERROR "CPack WIX failed with exit code ${_cpack_rc}")
endif()

file(GLOB _msi_files "${_wix_stage}/*.msi")
if(NOT _msi_files)
  file(REMOVE_RECURSE "${_wix_stage}")
  message(FATAL_ERROR "CPack WIX succeeded but produced no .msi files in ${_wix_stage}")
endif()

file(MAKE_DIRECTORY "${OUTPUT_DIR}")
foreach(_msi IN LISTS _msi_files)
  get_filename_component(_msi_name "${_msi}" NAME)
  file(COPY_FILE "${_msi}" "${OUTPUT_DIR}/${_msi_name}")
  message(STATUS "Copied WiX MSI installer to ${OUTPUT_DIR}/${_msi_name}")
endforeach()

file(REMOVE_RECURSE "${_wix_stage}")
