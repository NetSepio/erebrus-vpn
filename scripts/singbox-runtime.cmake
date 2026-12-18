if(CMAKE_SCRIPT_MODE_FILE)
  cmake_minimum_required(VERSION 3.13)
endif()

set(EREBRUS_SINGBOX_HELPER "${CMAKE_CURRENT_LIST_FILE}")

# Desktop sing-box is compiled from scripts/libbox-common.sh and
# scripts/patches/sing-box.patch. Upstream release archives for v1.14.9 are
# built with with_tailscale and are not downloaded.
function(erebrus_fetch_singbox platform output_variable)
  if(DEFINED ENV{SING_BOX_VERSION} AND NOT "$ENV{SING_BOX_VERSION}" STREQUAL "")
    message(FATAL_ERROR "Unset SING_BOX_VERSION. The desktop CLI is built from the commit in scripts/libbox-common.sh, not from an override or an upstream release archive.")
  endif()
  if(NOT platform MATCHES "^(windows-amd64|linux-amd64|linux-arm64|darwin-amd64|darwin-arm64)$")
    message(FATAL_ERROR "Unsupported sing-box runtime target '${platform}'.")
  endif()
  find_program(EREBRUS_BASH bash)
  if(NOT EREBRUS_BASH)
    message(FATAL_ERROR "bash is required to build sing-box from the pinned source.")
  endif()
  get_filename_component(root "${EREBRUS_SINGBOX_HELPER}" DIRECTORY)
  get_filename_component(root "${root}/.." ABSOLUTE)
  set(script "${root}/scripts/build-singbox-cli.sh")
  if(platform STREQUAL "windows-amd64")
    set(binary_name "sing-box.exe")
  else()
    set(binary_name "sing-box")
  endif()
  execute_process(
    COMMAND "${EREBRUS_BASH}" "${script}" "${platform}"
    RESULT_VARIABLE build_result
    OUTPUT_VARIABLE build_out
    ERROR_VARIABLE build_err
  )
  if(NOT build_result EQUAL 0)
    message(FATAL_ERROR "sing-box source build failed for ${platform}: ${build_err}\n${build_out}")
  endif()
  set(binary "${root}/bin/sing-box/${platform}/${binary_name}")
  if(NOT EXISTS "${binary}")
    message(FATAL_ERROR "sing-box source build did not write ${binary}")
  endif()
  set(${output_variable} "${binary}" PARENT_SCOPE)
endfunction()

function(erebrus_bundle_singbox target platform)
  if(platform STREQUAL "windows-amd64")
    set(expected_system "Windows")
    set(expected_flutter "windows-x64")
  elseif(platform STREQUAL "linux-amd64")
    set(expected_system "Linux")
    set(expected_flutter "linux-x64")
  else()
    message(FATAL_ERROR "Unsupported desktop runtime target ${platform}")
  endif()
  set(target_arch "${CMAKE_SYSTEM_PROCESSOR}")
  if(CMAKE_GENERATOR_PLATFORM)
    set(target_arch "${CMAKE_GENERATOR_PLATFORM}")
  elseif(CMAKE_VS_PLATFORM_NAME)
    set(target_arch "${CMAKE_VS_PLATFORM_NAME}")
  endif()
  string(TOLOWER "${target_arch}" target_arch)
  if(NOT CMAKE_SYSTEM_NAME STREQUAL expected_system
      OR NOT CMAKE_SIZEOF_VOID_P EQUAL 8
      OR NOT target_arch MATCHES "^(amd64|x86_64|x64)$")
    message(FATAL_ERROR "sing-box ${platform} cannot be bundled for ${CMAKE_SYSTEM_NAME}/${target_arch}. Build the supported x64 target; no runtime is pinned for this OS/architecture.")
  endif()
  if(FLUTTER_TARGET_PLATFORM AND NOT FLUTTER_TARGET_PLATFORM STREQUAL expected_flutter)
    message(FATAL_ERROR "sing-box ${platform} does not match Flutter target ${FLUTTER_TARGET_PLATFORM}.")
  endif()
  erebrus_fetch_singbox("${platform}" binary)
  set(EREBRUS_SINGBOX_BINARY "${binary}" PARENT_SCOPE)
  add_custom_target(erebrus_singbox_runtime ALL
    COMMAND "${CMAKE_COMMAND}" "-DSINGBOX_PLATFORM=${platform}"
      "-DSINGBOX_OUTPUT_DIRECTORY=$<TARGET_FILE_DIR:${target}>"
      -P "${EREBRUS_SINGBOX_HELPER}"
    DEPENDS ${target}
    VERBATIM)
endfunction()

if(CMAKE_SCRIPT_MODE_FILE STREQUAL CMAKE_CURRENT_LIST_FILE)
  if(NOT DEFINED SINGBOX_PLATFORM)
    message(FATAL_ERROR "Usage: cmake -DSINGBOX_PLATFORM=windows-amd64 (or linux-amd64) -P scripts/singbox-runtime.cmake")
  endif()
  erebrus_fetch_singbox("${SINGBOX_PLATFORM}" binary)
  if(DEFINED SINGBOX_OUTPUT_DIRECTORY)
    file(MAKE_DIRECTORY "${SINGBOX_OUTPUT_DIRECTORY}")
    execute_process(COMMAND "${CMAKE_COMMAND}" -E copy_if_different
      "${binary}" "${SINGBOX_OUTPUT_DIRECTORY}/"
      RESULT_VARIABLE copy_result)
    if(NOT copy_result EQUAL 0)
      message(FATAL_ERROR "Cannot package sing-box beside the executable in ${SINGBOX_OUTPUT_DIRECTORY}. Close the application and retry the build.")
    endif()
  endif()
  message(STATUS "Verified sing-box runtime: ${binary}")
endif()
