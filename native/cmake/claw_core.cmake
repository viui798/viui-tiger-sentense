include("${CMAKE_CURRENT_LIST_DIR}/claw_sources.cmake")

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
# 对齐 Lua 的 correction_incomplete。保留菜单，清除本轮提前上屏证据。
foreach(check IN ITEMS "generated[0]>=2048 && generated[1]>=2048"
                       "generated[budget-1]+count>2048" "generated[budget-1]>=2048")
  string(FIND "${adapted}" "${check}" position)
  if(position EQUAL -1)
    message(FATAL_ERROR "Unsupported TigerClaw correction budget")
  endif()
  string(REPLACE "${check}" "incomplete(${check})" adapted "${adapted}")
endforeach()
string(REPLACE "std::array<int,2> generated{};" [=[
    std::array<int,2> generated{};
    auto incomplete=[&](bool exhausted) {
        if(exhausted) {
            result.earlyCommitEvidence={};
            result.earlyCommitEvidence.confidenceTruncated=true;
        }
        return exhausted;
    };]=] adapted "${adapted}")
file(CONFIGURE OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/RimeDecoder.cpp"
  CONTENT "#include \"claw_personal.hpp\"\n${adapted}" @ONLY)
target_sources(tigerclaw_core PRIVATE "${CMAKE_CURRENT_BINARY_DIR}/RimeDecoder.cpp")

target_include_directories(tigerclaw_core PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src")
target_compile_features(tigerclaw_core PUBLIC cxx_std_20)
set_target_properties(tigerclaw_core PROPERTIES POSITION_INDEPENDENT_CODE ON)

add_executable(claw-import src/claw_import.cpp)
target_compile_features(claw-import PRIVATE cxx_std_20)
target_link_libraries(claw-import PRIVATE tigerclaw_core)
set_target_properties(claw-import PROPERTIES
  RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}")
install(TARGETS claw-import RUNTIME DESTINATION bin COMPONENT tiger)
if(MINGW)
  target_link_options(claw-import PRIVATE -municode)
endif()
