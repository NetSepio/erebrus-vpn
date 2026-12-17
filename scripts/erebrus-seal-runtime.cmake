# Builds erebrus-seal, the post-quantum seal helper, and bundles it beside the
# Windows or Linux executable, next to sing-box. See
# native/erebruspq/cmd/erebrus-seal and scripts/build-erebrus-seal.sh.
#
# With Go on PATH it is rebuilt on every build (Go's cache makes that quick).
# Without Go, a copy already under bin/erebrus-seal/<platform>/ is used, as in
# the Docker Linux build, which builds it on the host first.

set(EREBRUS_SEAL_ROOT "${CMAKE_CURRENT_LIST_DIR}/..")
get_filename_component(EREBRUS_SEAL_ROOT "${EREBRUS_SEAL_ROOT}" ABSOLUTE)

function(erebrus_bundle_seal target platform)
  if(platform STREQUAL "windows-amd64")
    set(goos "windows")
    set(name "erebrus-seal.exe")
    # A GUI-subsystem binary: no console window flashes when the app runs it.
    set(ldflags "-s -w -H=windowsgui")
  elseif(platform STREQUAL "linux-amd64")
    set(goos "linux")
    set(name "erebrus-seal")
    set(ldflags "-s -w")
  else()
    message(FATAL_ERROR "erebrus-seal has no build for ${platform}")
  endif()

  set(binary "${EREBRUS_SEAL_ROOT}/bin/erebrus-seal/${platform}/${name}")
  find_program(EREBRUS_GO go)
  if(EREBRUS_GO)
    add_custom_target(erebrus_seal_runtime ALL
      COMMAND "${CMAKE_COMMAND}" -E env CGO_ENABLED=0 GOOS=${goos} GOARCH=amd64
        "${EREBRUS_GO}" build -trimpath "-ldflags=${ldflags}" -o "${binary}"
        ./cmd/erebrus-seal
      WORKING_DIRECTORY "${EREBRUS_SEAL_ROOT}/native/erebruspq"
      COMMENT "Building erebrus-seal (${platform})"
      VERBATIM)
    add_dependencies(${target} erebrus_seal_runtime)
  elseif(NOT EXISTS "${binary}")
    message(FATAL_ERROR "erebrus-seal, the post-quantum seal helper, needs Go 1.25 or newer to build. Install Go, or run scripts/build-erebrus-seal.sh ${goos} on a machine that has it and copy bin/erebrus-seal here. Without it the app cannot seal a post-quantum key.")
  endif()

  # Beside the built executable for development runs; the install rules in
  # the platform CMakeLists put it in the release bundle. This is a target of
  # its own, as for sing-box, not a POST_BUILD command: the app target is
  # created in runner/, and CMake refuses build events on a target from any
  # other directory ("TARGET ... was not created in this directory"), which
  # stopped the v1.1.2 Windows and Linux release builds at configure time.
  add_custom_target(erebrus_seal_copy ALL
    COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${binary}" "$<TARGET_FILE_DIR:${target}>"
    VERBATIM)
  add_dependencies(erebrus_seal_copy ${target})
  set(EREBRUS_SEAL_BINARY "${binary}" PARENT_SCOPE)
endfunction()
