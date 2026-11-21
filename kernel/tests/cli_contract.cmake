file(MAKE_DIRECTORY "${TEST_DIR}")
file(WRITE "${TEST_DIR}/valid.tsv" "V\t1\t100\nP\tA\ts\tx\t10\t100\t110\n")
execute_process(COMMAND "${KERNEL}" "${TEST_DIR}/valid.tsv"
  RESULT_VARIABLE code OUTPUT_VARIABLE output ERROR_VARIABLE error)
if(NOT code EQUAL 0 OR NOT error STREQUAL "" OR
   NOT output MATCHES "^\\{\"calculation_version\":\"1\",\"recorded_pnl\":100,\"explained_pnl\":100,\"residual\":0,")
  message(FATAL_ERROR "valid file failed: code=${code}; output=${output}; error=${error}")
endif()
execute_process(COMMAND "${KERNEL}" "${TEST_DIR}/valid.tsv" extra
  RESULT_VARIABLE code OUTPUT_VARIABLE output ERROR_VARIABLE error)
if(NOT code EQUAL 2 OR NOT output STREQUAL "" OR NOT error MATCHES "usage:")
  message(FATAL_ERROR "extra argument contract failed")
endif()
execute_process(COMMAND "${KERNEL}" "${TEST_DIR}/absent.tsv"
  RESULT_VARIABLE code OUTPUT_VARIABLE output ERROR_VARIABLE error)
if(NOT code EQUAL 1 OR NOT output STREQUAL "" OR NOT error MATCHES "cannot open")
  message(FATAL_ERROR "missing file contract failed")
endif()
file(WRITE "${TEST_DIR}/malformed.tsv" "V\t1\t0\nP\tA\ts\tx\t0\t1\t2\nT\tA\ts\tx\tf\t1\t2\t1\t0\nT\tA\ts\tx\tf\t1\t2\t1\t0\n")
execute_process(COMMAND "${KERNEL}" "${TEST_DIR}/malformed.tsv"
  RESULT_VARIABLE code OUTPUT_VARIABLE output ERROR_VARIABLE error)
if(NOT code EQUAL 1 OR NOT output STREQUAL "" OR NOT error MATCHES "duplicate fill_id")
  message(FATAL_ERROR "malformed input contract failed")
endif()
file(WRITE "${TEST_DIR}/overflow.tsv" "V\t1\t0\nP\tA\ts\tx\t9223372036854775807\t0\t2\n")
execute_process(COMMAND "${KERNEL}" "${TEST_DIR}/overflow.tsv"
  RESULT_VARIABLE code OUTPUT_VARIABLE output ERROR_VARIABLE error)
if(NOT code EQUAL 1 OR NOT output STREQUAL "" OR NOT error MATCHES "overflow")
  message(FATAL_ERROR "overflow contract failed")
endif()
message(STATUS "CLI contract checks passed")
