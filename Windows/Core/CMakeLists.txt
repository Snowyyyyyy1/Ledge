cmake_minimum_required(VERSION 3.20)

project(ledge_core LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

add_library(ledge_core STATIC
    src/core.cpp
    src/icon_tint.cpp
    src/rescue_store.cpp
    src/update_handoff_store.cpp
)

target_include_directories(ledge_core
    PUBLIC
        ${CMAKE_CURRENT_SOURCE_DIR}/include
)

target_compile_features(ledge_core PUBLIC cxx_std_20)

if(WIN32)
    target_link_libraries(ledge_core PUBLIC kernel32)
endif()

if(MSVC)
    target_compile_options(ledge_core PRIVATE /W4 /permissive- /utf-8)
else()
    target_compile_options(ledge_core PRIVATE -Wall -Wextra -Wpedantic)
endif()

enable_testing()

add_executable(ledge_core_tests
    tests/core_tests.cpp
)
target_link_libraries(ledge_core_tests PRIVATE ledge_core)

if(MSVC)
    target_compile_options(ledge_core_tests PRIVATE /W4 /permissive- /utf-8)
else()
    target_compile_options(ledge_core_tests PRIVATE -Wall -Wextra -Wpedantic)
endif()

add_test(NAME ledge_core_tests COMMAND ledge_core_tests)

add_executable(ledge_foreground_target_tests tests/foreground_target_tests.cpp)
target_link_libraries(ledge_foreground_target_tests PRIVATE ledge_core)
add_test(NAME ledge_foreground_target_tests COMMAND ledge_foreground_target_tests)

add_executable(ledge_reveal_intent_tests tests/reveal_intent_tests.cpp)
target_link_libraries(ledge_reveal_intent_tests PRIVATE ledge_core)
add_test(NAME ledge_reveal_intent_tests COMMAND ledge_reveal_intent_tests)

add_executable(ledge_taskbar_intent_tests tests/taskbar_intent_tests.cpp)
target_link_libraries(ledge_taskbar_intent_tests PRIVATE ledge_core)
add_test(NAME ledge_taskbar_intent_tests COMMAND ledge_taskbar_intent_tests)

add_executable(ledge_update_handoff_store_tests tests/update_handoff_store_tests.cpp)
target_link_libraries(ledge_update_handoff_store_tests PRIVATE ledge_core)
if(MSVC)
    target_compile_options(ledge_update_handoff_store_tests PRIVATE /W4 /permissive- /utf-8)
else()
    target_compile_options(ledge_update_handoff_store_tests PRIVATE -Wall -Wextra -Wpedantic)
endif()
add_test(NAME ledge_update_handoff_store_tests COMMAND ledge_update_handoff_store_tests)

add_executable(ledge_native_dialog_tests tests/native_dialog_tests.cpp)
if(MSVC)
    target_compile_options(ledge_native_dialog_tests PRIVATE /W4 /permissive- /utf-8)
else()
    target_compile_options(ledge_native_dialog_tests PRIVATE -Wall -Wextra -Wpedantic)
endif()
add_test(NAME ledge_native_dialog_tests COMMAND ledge_native_dialog_tests)

# These source-contract/fault harnesses compile extracted production methods
# with a POSIX C++ driver. They complement, rather than replace, the Windows
# Native build and intentionally stay out of Windows CTest.
if(NOT WIN32)
    find_package(Python3 COMPONENTS Interpreter QUIET)
    if(Python3_Interpreter_FOUND)
        foreach(harness IN ITEMS app_taskbar_input taskbar_cache coordinator_stow_recovery
                geometry_monitor_attribution geometry_transaction performance_baseline maintenance_recovery
                reflow_cache taskbar_census_dirty taskbar_hook_bridge tray_takeover_menu
                display_boundary)
            add_test(NAME ledge_${harness}_tests
                COMMAND ${CMAKE_COMMAND} -E env "CXX=${CMAKE_CXX_COMPILER}"
                    ${Python3_EXECUTABLE}
                    ${CMAKE_CURRENT_SOURCE_DIR}/../Native/tests/${harness}_test.py -v)
        endforeach()
        add_test(NAME ledge_config_transaction_tests
            COMMAND ${CMAKE_COMMAND} -E env "CXX=${CMAKE_CXX_COMPILER}"
                ${Python3_EXECUTABLE}
                ${CMAKE_CURRENT_SOURCE_DIR}/../Native/tests/app_config_transaction_test.py -v)
        add_test(NAME ledge_window_recovery_tests
            COMMAND ${CMAKE_COMMAND} -E env "CXX=${CMAKE_CXX_COMPILER}"
                ${Python3_EXECUTABLE}
                ${CMAKE_CURRENT_SOURCE_DIR}/../Native/tests/window_controller_recovery_test.py -v)
    endif()
endif()
