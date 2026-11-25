cmake_minimum_required(VERSION 3.25)

project(LedgeWindows LANGUAGES CXX)

# Single source of truth for the Windows product version. A release build drives
# this from the git tag (see .github/workflows/windows-release.yml) via
# -DLEDGE_WINDOWS_VERSION=<tag without v>; local/VM development builds use this
# default. It flows into the native VERSIONINFO resource (read by WinSparkle),
# the generated version.h, the NSIS installer filename, and the appcast.
set(LEDGE_WINDOWS_VERSION "0.1.0" CACHE STRING "Ledge Windows product version (e.g. 0.1.0 or 1.2.3.4)")

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

enable_testing()

if(NOT WIN32)
    message(STATUS "Ledge Windows native target is skipped on this host; building the portable core only.")
endif()

add_subdirectory(Core)

if(WIN32)
    add_subdirectory(TaskbarHookAdapter)
    add_subdirectory(Native)
endif()
