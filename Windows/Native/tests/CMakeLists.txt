cmake_minimum_required(VERSION 3.20)
if(CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
    project(LedgeNativeConfigTests LANGUAGES CXX)
    include(CTest)
endif()

if(NOT BUILD_TESTING)
    return()
endif()

if(NOT WIN32 OR MINGW)
    message(FATAL_ERROR "Use Windows with MSVC or LLVM and the MSVC Windows SDK/UCRT.")
endif()

add_executable(ledge_native_config_tests app_config_roundtrip_tests.cpp ../AppConfig.cpp)
target_compile_features(ledge_native_config_tests PRIVATE cxx_std_20)
target_include_directories(ledge_native_config_tests PRIVATE .. ../../Core/include)
target_compile_definitions(ledge_native_config_tests PRIVATE
    UNICODE _UNICODE NOMINMAX WIN32_LEAN_AND_MEAN WINVER=0x0A00 _WIN32_WINNT=0x0A00)
target_link_libraries(ledge_native_config_tests PRIVATE advapi32)
if(MSVC)
    target_compile_options(ledge_native_config_tests PRIVATE /W4 /permissive- /utf-8)
else()
    target_compile_options(ledge_native_config_tests PRIVATE -Wall -Wextra -Wpedantic)
endif()
add_test(NAME ledge_native_config_roundtrip COMMAND ledge_native_config_tests)


if(NOT TARGET ledge_core)
    add_subdirectory("${CMAKE_CURRENT_LIST_DIR}/../../Core" "${CMAKE_CURRENT_BINARY_DIR}/core")
endif()

add_executable(ledge_native_maintenance_policy_tests
    maintenance_policy_tests.cpp
    ../Maintenance.cpp
)
target_compile_features(ledge_native_maintenance_policy_tests PRIVATE cxx_std_20)
target_include_directories(ledge_native_maintenance_policy_tests PRIVATE .. ../../Core/include)
target_compile_definitions(ledge_native_maintenance_policy_tests PRIVATE
    UNICODE _UNICODE NOMINMAX WIN32_LEAN_AND_MEAN WINVER=0x0A00 _WIN32_WINNT=0x0A00)
target_link_libraries(ledge_native_maintenance_policy_tests PRIVATE
    ledge_core shell32)
if(MSVC)
    target_compile_options(ledge_native_maintenance_policy_tests PRIVATE /W4 /permissive- /utf-8)
else()
    target_compile_options(ledge_native_maintenance_policy_tests PRIVATE -Wall -Wextra -Wpedantic)
endif()
add_test(NAME ledge_native_maintenance_policy COMMAND ledge_native_maintenance_policy_tests)

add_executable(ledge_tray_flyout_render_tests tray_flyout_render_tests.cpp ../TrayFlyout.cpp)
target_compile_features(ledge_tray_flyout_render_tests PRIVATE cxx_std_20)
target_compile_definitions(ledge_tray_flyout_render_tests PRIVATE
    UNICODE _UNICODE NOMINMAX WIN32_LEAN_AND_MEAN WINVER=0x0A00 _WIN32_WINNT=0x0A00)
target_link_libraries(ledge_tray_flyout_render_tests PRIVATE user32 gdi32 dwmapi shcore advapi32)
if(MSVC)
    target_compile_options(ledge_tray_flyout_render_tests PRIVATE /W4 /permissive- /utf-8)
else()
    target_compile_options(ledge_tray_flyout_render_tests PRIVATE -Wall -Wextra -Wpedantic)
endif()
add_test(NAME ledge_tray_flyout_render COMMAND ledge_tray_flyout_render_tests "${CMAKE_CURRENT_BINARY_DIR}")
