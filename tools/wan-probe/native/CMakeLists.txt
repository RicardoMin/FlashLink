# SPDX-License-Identifier: GPL-3.0-only
cmake_minimum_required(VERSION 3.24)
project(flashlink_wan_probe LANGUAGES C CXX)
option(FLASHLINK_ICE_ONLY "Build only the ICE transport, without router mapping or probes" OFF)

include(FetchContent)
# Package the ICE dependencies as static libraries.
set(CMAKE_SKIP_INSTALL_RULES ON)
set(CMAKE_POLICY_VERSION_MINIMUM 3.5)
set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
set(NO_TESTS ON CACHE BOOL "" FORCE)
FetchContent_Declare(libjuice
    GIT_REPOSITORY https://github.com/paullouisageneau/libjuice.git
    GIT_TAG 9924b454794e00237192c799b7d07d9c7b00af2e)
FetchContent_MakeAvailable(libjuice)
if(IOS)
    # The pinned upstream treats all Apple builds as macOS. Never resolve iOS
    # SDK headers through the build machine's Homebrew include directory.
    foreach(target IN ITEMS juice juice-static)
        get_target_property(juice_includes ${target} INCLUDE_DIRECTORIES)
        list(REMOVE_ITEM juice_includes "/usr/local/include")
        set_property(TARGET ${target} PROPERTY INCLUDE_DIRECTORIES "${juice_includes}")
    endforeach()
endif()
set(juice_src "${libjuice_SOURCE_DIR}")
include(stun-observer.cmake)
get_target_property(juice_dir juice BINARY_DIR)
file(RELATIVE_PATH juice_path "${CMAKE_BINARY_DIR}" "${juice_dir}")
file(CONFIGURE OUTPUT "${CMAKE_BINARY_DIR}/juice-path.txt" CONTENT "@juice_path@" @ONLY)

# Shared by the QUIC transport and the isolated loopback benchmark.
# Both must use the same patched config layout as the static ICE agent.
add_library(ice_lab STATIC ice_lab.c)
target_include_directories(ice_lab BEFORE PRIVATE "${juice_overlay}/include")
target_link_libraries(ice_lab PRIVATE LibJuice::LibJuice)
if(DISABLE_CONSENT_FRESHNESS)
    target_compile_definitions(ice_lab PRIVATE JUICE_DISABLE_CONSENT_FRESHNESS=1)
endif()

# Stage the notices even when the consumer needs only the ICE archives.
set(notices "${CMAKE_BINARY_DIR}/wan-licenses")
configure_file("${juice_src}/LICENSE" "${notices}/libjuice.txt" COPYONLY)
configure_file(libjuice-stun-observer.patch "${notices}/libjuice-stun-observer.patch" COPYONLY)
if(IOS OR FLASHLINK_ICE_ONLY)
    return()
endif()

add_executable(test_turn_server EXCLUDE_FROM_ALL tests/turn_server.cpp)
target_compile_features(test_turn_server PRIVATE cxx_std_17)
target_link_libraries(test_turn_server PRIVATE LibJuice::LibJuice)
add_executable(test_ice_relay EXCLUDE_FROM_ALL tests/ice_relay.cpp)
target_compile_features(test_ice_relay PRIVATE cxx_std_17)
target_include_directories(test_ice_relay BEFORE PRIVATE "${juice_overlay}/include")
target_link_libraries(test_ice_relay PRIVATE ice_lab LibJuice::LibJuice)
if(WIN32)
    target_link_libraries(test_ice_relay PRIVATE winmm)
endif()
if(WIN32 OR APPLE)
    set(PLUM_NO_EXAMPLE ON CACHE BOOL "" FORCE)
    if(WIN32)
        set(PLUM_STATIC_RUNTIME ON CACHE BOOL "" FORCE)
    endif()
    FetchContent_Declare(libplum
        GIT_REPOSITORY https://github.com/paullouisageneau/libplum.git
        GIT_TAG e4be508aad4297b190498c7e26552e0f495a9aa1 # 0.6.0
        PATCH_COMMAND "${CMAKE_COMMAND}" "-DGIT_EXECUTABLE=${GIT_EXECUTABLE}"
                      -P "${CMAKE_CURRENT_SOURCE_DIR}/patch-libplum.cmake")
    FetchContent_MakeAvailable(libplum)
    if(CMAKE_C_COMPILER_ID STREQUAL "MSVC" AND MSVC_VERSION GREATER_EQUAL 1944)
        target_compile_options(plum-static PRIVATE
            "$<$<CONFIG:Release>:/experimental:deterministic;/pathmap:${libplum_SOURCE_DIR}=libplum>")
    endif()
    # libjuice and libplum use the same names for private C helpers. Both are
    # statically linked into one executable; keep their implementations distinct.
    foreach(symbol IN ITEMS
        addr_get_len addr_get_port addr_is_any addr_is_equal addr_is_local
        addr_map_inet6_v4mapped addr_record_is_equal addr_record_to_string
        addr_resolve addr_set_port addr_to_string addr_unmap_inet6_v4mapped
        current_timestamp udp_create_socket udp_get_bound_addr udp_get_local_addr
        udp_get_port udp_recvfrom udp_sendto udp_sendto_self udp_set_diffserv)
        target_compile_definitions(plum-static PRIVATE "${symbol}=plum_private_${symbol}")
    endforeach()
    # Also check pre-populated FetchContent source trees, which skip PATCH_COMMAND.
    execute_process(COMMAND ${GIT_EXECUTABLE} apply --ignore-space-change --reverse --check
                    ${CMAKE_CURRENT_SOURCE_DIR}/libplum-session-leases.patch
                    WORKING_DIRECTORY ${libplum_SOURCE_DIR} COMMAND_ERROR_IS_FATAL ANY)
    # Shared session lease helper. Mobile ICE does not link router discovery.
    add_library(router_lease STATIC router_lease.c)
    target_link_libraries(router_lease PRIVATE LibPlum::LibPlumStatic)
    target_link_libraries(ice_lab PRIVATE router_lease)
    # Link fake libplum entry points, never a live router, in the lease test.
    add_executable(test_router_mapping EXCLUDE_FROM_ALL tests/router_mapping.cpp router_lease.c)
    target_compile_features(test_router_mapping PRIVATE cxx_std_17)
    target_include_directories(test_router_mapping PRIVATE "${libplum_SOURCE_DIR}/include" "${CMAKE_CURRENT_SOURCE_DIR}")
    target_compile_definitions(test_router_mapping PRIVATE PLUM_STATIC)
    if(WIN32)
        target_link_libraries(test_router_mapping PRIVATE ws2_32)
        add_executable(test_windows_ipv6 EXCLUDE_FROM_ALL tests/windows_ipv6.c)
        target_include_directories(test_windows_ipv6 PRIVATE "${juice_overlay}/src")
        target_link_libraries(test_windows_ipv6 PRIVATE LibJuice::LibJuice ws2_32)
    endif()
    configure_file("${libplum_SOURCE_DIR}/LICENSE" "${CMAKE_BINARY_DIR}/wan-licenses/libplum.txt" COPYONLY)
endif()
