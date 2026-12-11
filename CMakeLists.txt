cmake_minimum_required(VERSION 3.20)
project(tune_goose C)

# The package's native part is all Zig plus vendored C, and build.zig is its
# one build definition: this file only runs `zig build lib` and publishes the
# archive with the system libraries it needs.
find_program(ZIG_EXECUTABLE zig REQUIRED)

set(TUNE_ZIG_PREFIX "${CMAKE_CURRENT_BINARY_DIR}/zig")
set(TUNE_LIB "${TUNE_ZIG_PREFIX}/lib/${CMAKE_STATIC_LIBRARY_PREFIX}tune${CMAKE_STATIC_LIBRARY_SUFFIX}")
file(GLOB_RECURSE TUNE_SOURCES CONFIGURE_DEPENDS
    "${CMAKE_CURRENT_SOURCE_DIR}/src/*.zig"
    "${CMAKE_CURRENT_SOURCE_DIR}/src/*.c")
list(APPEND TUNE_SOURCES
    "${CMAKE_CURRENT_SOURCE_DIR}/build.zig"
    "${CMAKE_CURRENT_SOURCE_DIR}/vendor/stb_vorbis.c"
    "${CMAKE_CURRENT_SOURCE_DIR}/vendor/sokol_audio.h")

add_custom_command(
    OUTPUT "${TUNE_LIB}"
    COMMAND "${ZIG_EXECUTABLE}" build lib -Doptimize=ReleaseFast
            --prefix "${TUNE_ZIG_PREFIX}"
    DEPENDS ${TUNE_SOURCES}
    WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
    VERBATIM)
add_custom_target(tune_zig DEPENDS "${TUNE_LIB}")

# Goose links this target's whole closure from an app that imports `tune`.
# An interface library passes its build dependency on to whoever links it.
add_library(tune INTERFACE)
add_dependencies(tune tune_zig)
target_link_libraries(tune INTERFACE "${TUNE_LIB}")

if(APPLE)
    if(CMAKE_SYSTEM_NAME STREQUAL "iOS")
        target_link_libraries(tune INTERFACE
            "-framework AudioToolbox" "-framework AVFoundation" "-framework Foundation")
    else()
        target_link_libraries(tune INTERFACE "-framework AudioToolbox")
    endif()
elseif(WIN32)
    target_link_libraries(tune INTERFACE ole32 kernel32)
elseif(UNIX)
    target_link_libraries(tune INTERFACE pulse-simple pulse m pthread)
endif()
