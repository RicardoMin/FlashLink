# SPDX-License-Identifier: GPL-3.0-only
# FetchContent may run the patch step again on a populated build directory.
# Only skip a patch if every hunk is already present. A partial or conflicting
# patch must fail before building, just as it would on a clean checkout.
set(patch "${CMAKE_CURRENT_LIST_DIR}/libplum-session-leases.patch")
execute_process(COMMAND "${GIT_EXECUTABLE}" apply --ignore-space-change --reverse --check "${patch}"
                RESULT_VARIABLE needs_patch ERROR_QUIET)
if(needs_patch)
    execute_process(COMMAND "${GIT_EXECUTABLE}" apply --ignore-space-change "${patch}"
                    COMMAND_ERROR_IS_FATAL ANY)
endif()
