# Merged builds copy this plugin into librime/plugins.
if(NOT TIGER_CLAW_SOURCES)
  set(TIGER_CLAW_SOURCES "${CMAKE_CURRENT_LIST_DIR}/../../native/cmake/claw_sources.cmake")
endif()
include("${TIGER_CLAW_SOURCES}")

set(decoder_src "${TIGCITR_ENGINE}/SentenceDecoder.cpp")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${decoder_src}")
file(READ "${decoder_src}" decoder)
set(rank "if(selected==0)next.score-=decoder.options_.rankPenalty*c.logRank;")
string(FIND "${decoder}" "${rank}" position)
if(position EQUAL -1)
  message(FATAL_ERROR "Unsupported Tigcitr decoder revision")
endif()
string(REPLACE "${rank}" "${rank}
  if(selected==0 && !edits) {
      const double bonus=manualReward(raw.substr(position,codeLength),c.text);
      next.score+=bonus;
      supplementAdded+=bonus;
  }" adapted "${decoder}")
file(CONFIGURE OUTPUT RimeDecoder.cpp CONTENT "#include \"claw_personal.hpp\"\n${adapted}" @ONLY)
target_sources(tigerclaw_core PRIVATE "${CMAKE_CURRENT_BINARY_DIR}/RimeDecoder.cpp")
target_include_directories(tigerclaw_core PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
target_compile_features(tigerclaw_core PRIVATE cxx_std_20)
set_target_properties(tigerclaw_core PROPERTIES POSITION_INDEPENDENT_CODE ON)

add_executable(claw-import claw_import.cpp)
target_compile_features(claw-import PRIVATE cxx_std_20)
target_link_libraries(claw-import PRIVATE tigerclaw_core)
install(TARGETS claw-import RUNTIME DESTINATION bin COMPONENT tiger)
if(MINGW)
  target_link_options(claw-import PRIVATE -municode)
endif()
