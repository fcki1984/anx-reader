# The pinned flutter_tts Windows backend registers two waits per sentence
# with a dangling MethodResult on interruption. Reuse its channel, voice
# selection and settings. Patch only the build copy until upstream fixes it.
find_package(Git REQUIRED)
get_target_property(tts_dir flutter_tts_plugin SOURCE_DIR)
set(tts_patch "${CMAKE_CURRENT_LIST_DIR}/flutter_tts.patch")
set(tts_build "${CMAKE_CURRENT_BINARY_DIR}/tts")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${tts_patch}")
set(tts_source "${tts_dir}/flutter_tts_plugin.cpp")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${tts_source}")
# Use LF on both Windows and Linux. A zero-context patch must apply only to
# the exact source revision it was prepared for (flutter_tts 88d20d28).
file(READ "${tts_source}" tts_code)
string(SHA256 tts_hash "${tts_code}")
if(NOT tts_hash STREQUAL "75fa9d020573c5cac3247f82b94ea30e111c54125dead17f52d7d0f6cd965037")
  message(FATAL_ERROR "Review the Windows narration patch for the new flutter_tts source")
endif()
file(MAKE_DIRECTORY "${tts_build}")
file(WRITE "${tts_build}/flutter_tts_plugin.cpp" "${tts_code}")
configure_file("${tts_patch}" "${tts_build}/flutter_tts.patch" @ONLY NEWLINE_STYLE LF)
execute_process(
  COMMAND "${GIT_EXECUTABLE}" apply --unidiff-zero --no-index flutter_tts.patch
  WORKING_DIRECTORY "${tts_build}"
  RESULT_VARIABLE tts_patch_result
)
if(NOT tts_patch_result EQUAL 0)
  message(FATAL_ERROR "Check flutter_tts SAPI callbacks after the dependency change")
endif()
target_include_directories(flutter_tts_plugin PRIVATE "${tts_dir}")
set_property(TARGET flutter_tts_plugin PROPERTY SOURCES "${tts_build}/flutter_tts_plugin.cpp")
