cmake_minimum_required(VERSION 3.16)
project(pnltrace_kernel VERSION 1.0.0 LANGUAGES CXX)

add_library(pnltrace_core src/attribution.cpp)
target_include_directories(pnltrace_core PUBLIC include)
target_compile_features(pnltrace_core PUBLIC cxx_std_17)
set_target_properties(pnltrace_core PROPERTIES CXX_EXTENSIONS OFF)
if(MSVC)
  target_compile_options(pnltrace_core PRIVATE /W4 /permissive-)
else()
  target_compile_options(pnltrace_core PRIVATE -Wall -Wextra -Wpedantic -Wconversion)
endif()
add_executable(pnltrace-kernel src/main.cpp)
target_link_libraries(pnltrace-kernel PRIVATE pnltrace_core)

include(CTest)
if(BUILD_TESTING)
  add_executable(pnltrace-kernel-tests tests/attribution_test.cpp)
  target_link_libraries(pnltrace-kernel-tests PRIVATE pnltrace_core)
  add_test(NAME attribution COMMAND pnltrace-kernel-tests)
  add_test(NAME missing-argument COMMAND pnltrace-kernel)
  set_tests_properties(missing-argument PROPERTIES WILL_FAIL TRUE)
  add_test(NAME cli-contract COMMAND "${CMAKE_COMMAND}"
    "-DKERNEL=$<TARGET_FILE:pnltrace-kernel>"
    "-DTEST_DIR=${CMAKE_CURRENT_BINARY_DIR}/cli fixtures"
    -P "${CMAKE_CURRENT_SOURCE_DIR}/tests/cli_contract.cmake")
endif()
