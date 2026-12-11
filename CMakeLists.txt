cmake_minimum_required(VERSION 3.20)
project(tune_goose C)
set(CMAKE_C_STANDARD 11)

find_program(ZIG_EXECUTABLE zig REQUIRED)

set(TUNE_CORE_LIB "${CMAKE_CURRENT_BINARY_DIR}/libtune_core.a")
add_custom_command(
    OUTPUT "${TUNE_CORE_LIB}"
    COMMAND "${ZIG_EXECUTABLE}" build-lib
            "${CMAKE_CURRENT_SOURCE_DIR}/src/tune.zig"
            -static -OReleaseSmall
            "-femit-bin=${TUNE_CORE_LIB}"
    DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/src/tune.zig"
    WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
    VERBATIM)

add_custom_target(tune_core_build DEPENDS "${TUNE_CORE_LIB}")

add_library(tune_impl STATIC
    src/goose_tune.c
    src/goose_host.c)
add_dependencies(tune_impl tune_core_build)
target_include_directories(tune_impl PUBLIC
    "${CMAKE_CURRENT_SOURCE_DIR}/include"
    PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/references")
target_link_libraries(tune_impl PUBLIC "${TUNE_CORE_LIB}")
if(NOT MSVC)
    target_link_libraries(tune_impl PUBLIC m)
endif()

find_package(Threads REQUIRED)
target_link_libraries(tune_impl PUBLIC Threads::Threads)

if(APPLE)
    target_link_libraries(tune_impl PUBLIC "-framework AudioToolbox")
elseif(WIN32)
    target_link_libraries(tune_impl PUBLIC ole32 kernel32)
elseif(UNIX)
    find_path(PULSE_INCLUDE_DIR pulse/simple.h)
    find_library(PULSE_SIMPLE_LIBRARY pulse-simple)
    find_library(PULSE_LIBRARY pulse)
    find_path(ALSA_INCLUDE_DIR alsa/asoundlib.h)
    find_library(ALSA_LIBRARY asound)
    if(PULSE_INCLUDE_DIR AND PULSE_SIMPLE_LIBRARY AND PULSE_LIBRARY)
        target_include_directories(tune_impl PRIVATE "${PULSE_INCLUDE_DIR}")
        target_link_libraries(tune_impl PUBLIC "${PULSE_SIMPLE_LIBRARY}" "${PULSE_LIBRARY}")
    elseif(ALSA_INCLUDE_DIR AND ALSA_LIBRARY)
        target_include_directories(tune_impl PRIVATE "${ALSA_INCLUDE_DIR}")
        target_compile_definitions(tune_impl PRIVATE SAUDIO_USE_ALSA)
        target_link_libraries(tune_impl PUBLIC "${ALSA_LIBRARY}")
    else()
        target_compile_definitions(tune_impl PRIVATE SOKOL_DUMMY_BACKEND)
        message(WARNING "tune host: no PulseAudio or ALSA headers; audio is disabled")
    endif()
endif()

# Goose links this interface target from an app that imports `tune`.
add_library(tune INTERFACE)
target_link_libraries(tune INTERFACE tune_impl)
