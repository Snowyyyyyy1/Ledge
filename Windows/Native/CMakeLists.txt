cmake_minimum_required(VERSION 3.20)

project(LedgeNative LANGUAGES CXX)

if(NOT WIN32)
    message(STATUS "Ledge Windows Native spike is Windows-only; no target will be built on this host.")
    return()
endif()

if(CMAKE_SIZEOF_VOID_P LESS 8)
    message(FATAL_ERROR "LedgeNative requires a 64-bit Windows target (x64 or ARM64).")
endif()

if(MINGW)
    message(FATAL_ERROR
        "LedgeNative does not support MinGW/GCC-style Windows toolchains. "
        "Use MSVC or LLVM Clang with the MSVC Windows SDK and UCRT.")
elseif(NOT MSVC AND NOT CMAKE_CXX_COMPILER_ID STREQUAL "Clang")
    message(FATAL_ERROR
        "LedgeNative supports MSVC or LLVM Clang with the MSVC Windows SDK and UCRT. "
        "Select a Visual Studio/MSVC or LLVM Clang toolchain.")
endif()

if(NOT TARGET ledge_core)
    add_subdirectory(
        "${CMAKE_CURRENT_LIST_DIR}/../Core"
        "${CMAKE_CURRENT_BINARY_DIR}/ledge_core"
    )
endif()

# --- Version source of truth ---------------------------------------------
# LEDGE_WINDOWS_VERSION comes from the parent project (root Windows/CMakeLists.txt).
# Derive the 4-tuple VERSIONINFO FILEVERSION/PRODUCTVERSION from the dotted string.
if(NOT DEFINED LEDGE_WINDOWS_VERSION)
    set(LEDGE_WINDOWS_VERSION "0.1.0")
endif()
string(REPLACE "." ";" _version_parts "${LEDGE_WINDOWS_VERSION}")
list(LENGTH _version_parts _version_parts_count)
set(_version_tuple "")
set(_index 0)
foreach(_part IN LISTS _version_parts)
    if(_version_tuple STREQUAL "")
        set(_version_tuple "${_part}")
    else()
        string(APPEND _version_tuple ",${_part}")
    endif()
    math(EXPR _index "${_index} + 1")
endforeach()
while(_index LESS 4)
    if(_version_tuple STREQUAL "")
        set(_version_tuple "0")
    else()
        string(APPEND _version_tuple ",0")
    endif()
    math(EXPR _index "${_index} + 1")
endwhile()
set(LEDGE_VERSION_TUPLE "${_version_tuple}")

set(_generated_dir "${CMAKE_CURRENT_BINARY_DIR}/generated")

# Resource-script inputs are absolute because rc.exe resolves a quoted include
# and an ICON path against its own working directory, not the script's.
set(LEDGE_NATIVE_DIR "${CMAKE_CURRENT_LIST_DIR}")
set(LEDGE_ICON_FILE "${CMAKE_CURRENT_LIST_DIR}/../Assets/Ledge.ico")
if(NOT EXISTS "${LEDGE_ICON_FILE}")
    message(FATAL_ERROR
        "Windows product icon is missing: ${LEDGE_ICON_FILE}. "
        "The executable, the tray and the installer all embed it; regenerate it with macOS/scripts/make-icons.py.")
endif()

configure_file(
    "${CMAKE_CURRENT_LIST_DIR}/version.h.in"
    "${_generated_dir}/version.h"
    @ONLY
)
configure_file(
    "${CMAKE_CURRENT_LIST_DIR}/version.rc.in"
    "${_generated_dir}/version.rc"
    @ONLY
)

# --- Update channel (WinSparkle) -----------------------------------------
# LEDGE_UPDATE_APPCAST_URL and LEDGE_UPDATE_EDDSA_PUB_KEY are injected by the
# release workflow; empty by default so development builds compile with the
# channel disabled (see Update.cpp / Update.h).
set(LEDGE_UPDATE_APPCAST_URL "" CACHE STRING "WinSparkle appcast URL (release only)")
set(LEDGE_UPDATE_EDDSA_PUB_KEY "" CACHE STRING "WinSparkle EdDSA public key, base64 (release only)")
configure_file(
    "${CMAKE_CURRENT_LIST_DIR}/update_config.h.in"
    "${_generated_dir}/update_config.h"
    @ONLY
)

# The WinSparkle binary (DLL + import lib) is fetched per-architecture rather
# than checked in. The bundle script / release workflow downloads the release
# zip once (idempotent) into LEDGE_WINSPARKLE_ROOT and passes it here. When it
# is absent, LedgeNative builds with stubs and the update path is unavailable.
set(LEDGE_WINSPARKLE_ROOT "" CACHE PATH "Extracted WinSparkle release root")
set(LEDGE_WINSPARKLE_ARCH "" CACHE STRING "WinSparkle architecture (x64|ARM64); derived if empty")
set(LEDGE_WINSPARKLE_INCLUDE "${CMAKE_CURRENT_LIST_DIR}/../third_party/winsparkle/include" CACHE PATH "Vendored WinSparkle headers")
set(_winsparkle_arch "${LEDGE_WINSPARKLE_ARCH}")
if(_winsparkle_arch STREQUAL "")
    if(CMAKE_GENERATOR_PLATFORM STREQUAL "ARM64")
        set(_winsparkle_arch "ARM64")
    elseif(CMAKE_GENERATOR_PLATFORM STREQUAL "x64")
        set(_winsparkle_arch "x64")
    elseif(CMAKE_SYSTEM_PROCESSOR STREQUAL "ARM64")
        set(_winsparkle_arch "ARM64")
    elseif(CMAKE_SYSTEM_PROCESSOR STREQUAL "AMD64")
        set(_winsparkle_arch "x64")
    else()
        set(_winsparkle_arch "")
    endif()
endif()
set(_have_winsparkle FALSE)
if(NOT LEDGE_WINSPARKLE_ROOT STREQUAL ""
    AND NOT _winsparkle_arch STREQUAL ""
    AND EXISTS "${LEDGE_WINSPARKLE_INCLUDE}/winsparkle.h")
    set(_winsparkle_bin "${LEDGE_WINSPARKLE_ROOT}/${_winsparkle_arch}/Release")
    if(EXISTS "${_winsparkle_bin}/WinSparkle.lib" AND EXISTS "${_winsparkle_bin}/WinSparkle.dll")
        set(_have_winsparkle TRUE)
    else()
        message(WARNING "LEDGE_WINSPARKLE_ROOT set but ${_winsparkle_bin}/WinSparkle.{lib,dll} missing; update channel disabled")
    endif()
elseif(NOT LEDGE_WINSPARKLE_ROOT STREQUAL "")
    message(WARNING "LEDGE_WINSPARKLE_ROOT set but the vendored winsparkle.h is missing; update channel disabled")
endif()

add_executable(LedgeNative WIN32
    App.cpp
    App.h
    AppConfig.cpp
    AppConfig.h
    EdgeIndicator.cpp
    EdgeIndicator.h
    SnapPreview.cpp
    SnapPreview.h
    PinControl.cpp
    PinControl.h
    TrayFlyout.cpp
    TrayFlyout.h
    Log.cpp
    Log.h
    Tray.cpp
    Tray.h
    TaskbarIntent.cpp
    TaskbarIntent.h
    Update.cpp
    Update.h
    WindowCoordinator.cpp
    WindowCoordinator.h
    TaskbarHookBridge.cpp
    TaskbarHookBridge.h
    WindowController.cpp
    WindowControllerEvents.cpp
    WindowControllerExpand.cpp
    WindowControllerGeometry.cpp
    WindowControllerMinimize.cpp
    WindowControllerMotion.cpp
    WindowControllerReplay.cpp
    WindowControllerRescue.cpp
    WindowControllerStow.cpp
    WindowControllerSupport.h
    WindowController.h
    Maintenance.cpp
    Maintenance.h
    Ledge.rc
    "${_generated_dir}/version.rc"
    main.cpp
)

target_compile_features(LedgeNative PRIVATE cxx_std_20)
target_include_directories(LedgeNative PRIVATE
    "${CMAKE_CURRENT_LIST_DIR}/include"
    "${CMAKE_CURRENT_LIST_DIR}/../Shared"
    "${CMAKE_CURRENT_LIST_DIR}/../TaskbarHookAdapter"
    "${_generated_dir}"
)
target_compile_definitions(LedgeNative PRIVATE
    UNICODE
    _UNICODE
    NOMINMAX
    WIN32_LEAN_AND_MEAN
    WINVER=0x0A00
    _WIN32_WINNT=0x0A00
)
target_link_libraries(LedgeNative PRIVATE
    ledge_core
    user32
    shell32
    gdi32
    comctl32
    advapi32
    dwmapi
    uxtheme
    winmm
    uiautomationcore
    ole32
    propsys
    shcore
    ledge_taskbar_ipc
)

if(TARGET LedgeTaskbarHook)
    # Build the Explorer hook before LedgeNative and place the DLL beside the
    # native executable. The bridge discovers this exact filename at runtime.
    add_dependencies(LedgeNative LedgeTaskbarHook)
    add_custom_command(TARGET LedgeNative POST_BUILD
        COMMAND "${CMAKE_COMMAND}" -E copy_if_different
            "$<TARGET_FILE:LedgeTaskbarHook>"
            "$<TARGET_FILE_DIR:LedgeNative>"
        COMMENT "Copying LedgeTaskbarHook.dll next to LedgeNative.exe")
endif()

if(_have_winsparkle)
    target_include_directories(LedgeNative PRIVATE "${LEDGE_WINSPARKLE_INCLUDE}")
    target_link_libraries(LedgeNative PRIVATE "${_winsparkle_bin}/WinSparkle.lib")
    target_compile_definitions(LedgeNative PRIVATE LEDGE_WINSPARKLE_FOUND=1)
    # WinSparkle.dll is loaded at runtime; keep it beside the exe for local
    # run-from-build-tree development. The bundle script also copies it.
    add_custom_command(TARGET LedgeNative POST_BUILD
        COMMAND "${CMAKE_COMMAND}" -E copy_if_different
            "${_winsparkle_bin}/WinSparkle.dll"
            "$<TARGET_FILE_DIR:LedgeNative>"
        COMMENT "Copying WinSparkle.dll next to LedgeNative.exe")
endif()

if(MSVC)
    # Native sources contain UTF-8 tray labels. Without an explicit input
    # encoding MSVC uses the host code page, which can turn a UTF-8 byte
    # sequence into an unterminated wide string on Chinese Windows hosts.
    target_compile_options(LedgeNative PRIVATE /W4 /permissive- /utf-8)
    target_link_options(LedgeNative PRIVATE /MANIFEST:NO)
else()
    target_compile_options(LedgeNative PRIVATE -Wall -Wextra -Wpedantic)
endif()

include(CTest)
if(BUILD_TESTING)
    add_subdirectory(tests)
endif()

# In-process runtime for the modern managed Ledge.exe host. The legacy
# LedgeNative.exe target above remains a self-contained maintenance helper.
add_library(LedgeNativeRuntime SHARED
    ledge_native_api.cpp
    App.cpp App.h AppConfig.cpp AppConfig.h EdgeIndicator.cpp EdgeIndicator.h
    SnapPreview.cpp SnapPreview.h PinControl.cpp PinControl.h TrayFlyout.cpp TrayFlyout.h Log.cpp Log.h
    Tray.cpp Tray.h TaskbarIntent.cpp TaskbarIntent.h Update.cpp Update.h
    WindowCoordinator.cpp WindowCoordinator.h WindowController.cpp WindowController.h
    WindowControllerEvents.cpp WindowControllerExpand.cpp WindowControllerGeometry.cpp
    WindowControllerMinimize.cpp WindowControllerMotion.cpp WindowControllerReplay.cpp
    WindowControllerRescue.cpp WindowControllerStow.cpp WindowControllerSupport.h
    Maintenance.cpp Maintenance.h
    Ledge.rc "${_generated_dir}/version.rc"
)
set_target_properties(LedgeNativeRuntime PROPERTIES OUTPUT_NAME LedgeNative)
target_compile_features(LedgeNativeRuntime PRIVATE cxx_std_20)
target_include_directories(LedgeNativeRuntime PRIVATE
    "${CMAKE_CURRENT_LIST_DIR}/include" "${CMAKE_CURRENT_LIST_DIR}/../Shared" "${_generated_dir}")
target_compile_definitions(LedgeNativeRuntime PRIVATE
    LEDGE_NATIVE_BUILD UNICODE _UNICODE NOMINMAX WIN32_LEAN_AND_MEAN
    WINVER=0x0A00 _WIN32_WINNT=0x0A00)
target_link_libraries(LedgeNativeRuntime PRIVATE
    ledge_core user32 shell32 gdi32 comctl32 advapi32 dwmapi uxtheme winmm
    uiautomationcore ole32 propsys shcore)
if(_have_winsparkle)
    target_include_directories(LedgeNativeRuntime PRIVATE "${LEDGE_WINSPARKLE_INCLUDE}")
    target_link_libraries(LedgeNativeRuntime PRIVATE "${_winsparkle_bin}/WinSparkle.lib")
    target_compile_definitions(LedgeNativeRuntime PRIVATE LEDGE_WINSPARKLE_FOUND=1)
    add_custom_command(TARGET LedgeNativeRuntime POST_BUILD
        COMMAND "${CMAKE_COMMAND}" -E copy_if_different
        "${_winsparkle_bin}/WinSparkle.dll" "$<TARGET_FILE_DIR:LedgeNativeRuntime>")
endif()
if(MSVC)
    target_compile_options(LedgeNativeRuntime PRIVATE /W4 /permissive- /utf-8)
    target_link_options(LedgeNativeRuntime PRIVATE /MANIFEST:NO)
else()
    target_compile_options(LedgeNativeRuntime PRIVATE -Wall -Wextra -Wpedantic)
endif()

# Both the standalone maintenance target and embedded runtime compile App.cpp.
foreach(_target LedgeNative LedgeNativeRuntime)
    target_sources(${_target} PRIVATE TaskbarHookBridge.cpp TaskbarHookBridge.h)
    target_link_libraries(${_target} PRIVATE ledge_taskbar_ipc)
endforeach()
if(TARGET LedgeTaskbarHook)
    add_dependencies(LedgeNativeRuntime LedgeTaskbarHook)
endif()
