cmake_minimum_required(VERSION 3.25)
project(LedgeTaskbarHookAdapter LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
enable_testing()

add_executable(click_policy_tests ClickPolicyTests.cpp)
target_compile_features(click_policy_tests PRIVATE cxx_std_20)
add_test(NAME click_policy COMMAND click_policy_tests)

if(WIN32)
    if(NOT MSVC OR NOT CMAKE_SIZEOF_VOID_P EQUAL 8)
        message(FATAL_ERROR "Native x64 or ARM64 MSVC required")
    endif()

    # The IPC transport is part of LedgeNative even when the build machine does
    # not have the optional Explorer hook dependency. In that case the bridge
    # remains fail-closed and the legacy path stays available.
    add_library(ledge_taskbar_ipc STATIC CommitIpc.cpp)
    target_include_directories(ledge_taskbar_ipc PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}")
    target_compile_definitions(ledge_taskbar_ipc PUBLIC
        UNICODE _UNICODE WIN32_LEAN_AND_MEAN NOMINMAX
        WINVER=0x0A00 _WIN32_WINNT=0x0A00)
    target_compile_options(ledge_taskbar_ipc PRIVATE /W4 /WX /permissive- /utf-8)
    target_link_libraries(ledge_taskbar_ipc PUBLIC advapi32 bcrypt)

    add_executable(commit_ipc_tests CommitIpcTests.cpp CommitIpc.cpp)
    target_compile_definitions(commit_ipc_tests PRIVATE LEDGE_IPC_SELF_TEST UNICODE _UNICODE WIN32_LEAN_AND_MEAN NOMINMAX WINVER=0x0A00 _WIN32_WINNT=0x0A00)
    target_compile_options(commit_ipc_tests PRIVATE /W4 /WX /permissive- /utf-8)
    target_link_libraries(commit_ipc_tests PRIVATE advapi32 bcrypt)
    add_test(NAME taskbar_commit_ipc COMMAND commit_ipc_tests)

    # Exercise the real symbol gate without Detours or Explorer interaction.
    # With no arguments the executable runs only null/self rejection cases;
    # offline positive validation remains an explicit manual invocation.
    add_executable(symbol_gate_tests SymbolGateTests.cpp SymbolGate.cpp)
    target_compile_definitions(symbol_gate_tests PRIVATE
        UNICODE _UNICODE WIN32_LEAN_AND_MEAN NOMINMAX
        WINVER=0x0A00 _WIN32_WINNT=0x0A00)
    target_compile_options(symbol_gate_tests PRIVATE /W4 /WX /permissive- /utf-8)
    target_link_libraries(symbol_gate_tests PRIVATE advapi32 user32)
    add_test(NAME symbol_gate_negative COMMAND symbol_gate_tests)

    option(LEDGE_BUILD_TASKBAR_HOOK
        "Build the exact-build-gated Explorer Taskbar hook DLL" ON)
    set(DETOURS_SOURCE_DIR "" CACHE PATH
        "Official pinned Microsoft Detours source checkout")
    set(_have_detours FALSE)
    set(_taskbar_hook_arch FALSE)
    # Prefer the explicit VS target over the host processor when cross-building.
    set(_hook_platform "${CMAKE_GENERATOR_PLATFORM}")
    if(NOT _hook_platform)
        set(_hook_platform "${CMAKE_SYSTEM_PROCESSOR}")
    endif()
    if(_hook_platform STREQUAL "ARM64" OR _hook_platform STREQUAL "arm64" OR
       _hook_platform STREQUAL "x64" OR _hook_platform STREQUAL "AMD64" OR
       _hook_platform STREQUAL "amd64" OR _hook_platform STREQUAL "x86_64")
        set(_taskbar_hook_arch TRUE)
    endif()
    if(LEDGE_BUILD_TASKBAR_HOOK AND NOT _taskbar_hook_arch)
        message(STATUS "Taskbar hook DLL disabled: only native x64 and ARM64 targets are supported")
    elseif(LEDGE_BUILD_TASKBAR_HOOK)
        if(EXISTS "${DETOURS_SOURCE_DIR}/src/detours.cpp")
            include("${CMAKE_CURRENT_SOURCE_DIR}/DetoursPin.cmake")
            set(_have_detours TRUE)
        else()
            message(WARNING
                "Taskbar hook DLL disabled: set DETOURS_SOURCE_DIR to the pinned "
                "Microsoft Detours checkout; LedgeNative will build fail-closed.")
        endif()
    endif()

    if(_have_detours)
        add_library(detours STATIC
            "${DETOURS_SOURCE_DIR}/src/detours.cpp"
            "${DETOURS_SOURCE_DIR}/src/modules.cpp"
            "${DETOURS_SOURCE_DIR}/src/disasm.cpp"
            "${DETOURS_SOURCE_DIR}/src/image.cpp"
            "${DETOURS_SOURCE_DIR}/src/creatwth.cpp"
            "${DETOURS_SOURCE_DIR}/src/disolx86.cpp"
            "${DETOURS_SOURCE_DIR}/src/disolx64.cpp"
            "${DETOURS_SOURCE_DIR}/src/disolia64.cpp"
            "${DETOURS_SOURCE_DIR}/src/disolarm.cpp"
            "${DETOURS_SOURCE_DIR}/src/disolarm64.cpp")
        target_include_directories(detours PUBLIC "${DETOURS_SOURCE_DIR}/src")
        target_compile_definitions(detours PRIVATE WIN32_LEAN_AND_MEAN _WIN32_WINNT=0x0A00)
        target_compile_options(detours PRIVATE /W4 /WX /permissive- /utf-8)

        add_library(LedgeTaskbarHook SHARED
            HookAdapter.cpp
            HookAdapter.h
            SymbolGate.cpp
            SymbolGate.h
            VerifiedBuildTypes.h
            VerifiedBuildCatalog.h
            VerifiedBuild.h
            VerifiedBuildX64.h
            CommitProtocol.h
            HookEntry.cpp
            ThreadMessageLoader.cpp
            ThreadMessageLoader.h)
        target_include_directories(LedgeTaskbarHook PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
        target_compile_definitions(LedgeTaskbarHook PRIVATE
            UNICODE _UNICODE WIN32_LEAN_AND_MEAN NOMINMAX
            WINVER=0x0A00 _WIN32_WINNT=0x0A00)
        target_compile_options(LedgeTaskbarHook PRIVATE /W4 /WX /permissive- /utf-8)
        target_link_libraries(LedgeTaskbarHook PRIVATE detours ledge_taskbar_ipc advapi32 bcrypt)

        add_executable(hook_fixture_tests HookTests.cpp Fixture.cpp HookAdapter.cpp SymbolGate.cpp)
        target_compile_definitions(hook_fixture_tests PRIVATE LEDGE_HOOK_SELF_TEST)
        target_include_directories(hook_fixture_tests PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
        target_compile_definitions(hook_fixture_tests PRIVATE
            UNICODE _UNICODE WIN32_LEAN_AND_MEAN NOMINMAX
            WINVER=0x0A00 _WIN32_WINNT=0x0A00)
        target_compile_options(hook_fixture_tests PRIVATE /W4 /WX /permissive- /utf-8)
        target_link_libraries(hook_fixture_tests PRIVATE detours advapi32)
        add_test(NAME actual_detour_fixture COMMAND hook_fixture_tests)
    endif()
endif()
