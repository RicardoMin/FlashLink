add_executable(sunshine ${SUNSHINE_TARGET_FILES})
if(WIN32)
    include(targets/windows)
    set_source_files_properties("${HOST_DEPS}/ViGEmClient/src/ViGEmClient.cpp" PROPERTIES
        COMPILE_DEFINITIONS "UNICODE=1;ERROR_INVALID_DEVICE_OBJECT_PARAMETER=650"
        COMPILE_OPTIONS "-Wno-unknown-pragmas;-Wno-misleading-indentation;-Wno-class-memaccess;-Wno-unused-function;-Wno-unused-variable;-Wno-missing-field-initializers")
    if(CMAKE_BUILD_TYPE MATCHES "^[Dd]ebug$")
        set_source_files_properties(src/nvhttp.cpp PROPERTIES COMPILE_OPTIONS -O2)
    endif()
else()
    include(targets/macos)
endif()

target_link_libraries(sunshine PRIVATE ${SUNSHINE_EXTERNAL_LIBRARIES} ${EXTRA_LIBS})
target_compile_definitions(sunshine PRIVATE ${SUNSHINE_DEFINITIONS})
target_compile_options(sunshine PRIVATE "$<$<COMPILE_LANGUAGE:CXX,OBJCXX>:${SUNSHINE_COMPILE_OPTIONS}>")
target_link_options(sunshine PRIVATE ${SUNSHINE_LINK_OPTIONS})
