# SPDX-License-Identifier: GPL-3.0-only
# Keep the pinned sources read-only: desktop and Android builds can share them.
find_package(Git REQUIRED)
set(path "${CMAKE_CURRENT_LIST_DIR}/libjuice-stun-observer.patch")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${path}")
file(SHA256 "${path}" digest)
set(signature "${juice_src}${digest}")
# Include the upstream revisions in the key when updating the FetchContent pins.
file(SHA256 "${juice_src}/src/agent.c" juice_hash)
file(SHA256 "${juice_src}/src/server.c" turn_server_hash)
string(SHA256 digest "${signature}${juice_hash}${turn_server_hash}")
string(SUBSTRING "${digest}" 0 12 key)
set(overlay "${CMAKE_CURRENT_BINARY_DIR}/ice-src-${key}")
set(juice_overlay "${overlay}/deps/libjuice")
if(NOT EXISTS "${overlay}/patched")
    file(COPY "${juice_src}/src" "${juice_src}/include" DESTINATION "${juice_overlay}")
    execute_process(COMMAND "${GIT_EXECUTABLE}" apply --no-index --ignore-space-change "${path}"
                    WORKING_DIRECTORY "${juice_overlay}" COMMAND_ERROR_IS_FATAL ANY)
    file(TOUCH "${overlay}/patched")
endif()

foreach(target IN ITEMS juice juice-static)
    get_target_property(sources ${target} SOURCES)
    string(REPLACE "${juice_src}/" "${juice_overlay}/" sources "${sources}")
    set_property(TARGET ${target} PROPERTY SOURCES "${sources}")
    target_include_directories(${target} BEFORE PRIVATE "${juice_overlay}/include/juice")
    if(ANDROID)
        target_compile_options(${target} PRIVATE "-ffile-prefix-map=${juice_overlay}=libjuice")
    elseif(CMAKE_C_COMPILER_ID STREQUAL "MSVC" AND MSVC_VERSION GREATER_EQUAL 1944)
        target_compile_options(${target} PRIVATE
            "$<$<CONFIG:Release>:/experimental:deterministic;/pathmap:${juice_overlay}=libjuice>")
    endif()
endforeach()
