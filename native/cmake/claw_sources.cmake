if(NOT EXISTS "${TIGCITR_ENGINE}/SentenceSession.cpp")
  message(FATAL_ERROR "Set TIGCITR_ENGINE to the pinned TigerClaw engine directory")
endif()
if(MSVC)
  add_compile_options(/utf-8 /bigobj)
endif()

# 引号包含会先搜索源文件所在目录。让所有编译单元共用同一份适配头，
# 保留外部检出原样，源文件改动时由 CMake 自动更新副本。
set(claw_dir "${CMAKE_CURRENT_BINARY_DIR}/claw")
file(GLOB claw_headers CONFIGURE_DEPENDS "${TIGCITR_ENGINE}/*.h" "${TIGCITR_ENGINE}/*.inc")
set(ngram_src "${TIGCITR_ENGINE}/SentenceNgram.h")
list(REMOVE_ITEM claw_headers "${ngram_src}")
foreach(header IN LISTS claw_headers)
  get_filename_component(name "${header}" NAME)
  configure_file("${header}" "${claw_dir}/${name}" COPYONLY)
endforeach()
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${ngram_src}")
file(READ "${ngram_src}" ngram)
string(REPLACE "mappedBytes() const {return length_;}" "mappedBytes() const override {return length_;}" ngram "${ngram}")
string(REPLACE "baseAddress() const {return data_;}" "baseAddress() const override {return data_;}" ngram "${ngram}")
file(CONFIGURE OUTPUT "${claw_dir}/SentenceNgram.h" CONTENT "${ngram}" @ONLY)

add_library(tigerclaw_core STATIC)
foreach(unit AddWord LexiconSerialize Text SentenceAutoCommit
        SentenceCharacterRanks SentenceNgram)
  configure_file("${TIGCITR_ENGINE}/${unit}.cpp" "${claw_dir}/${unit}.cpp" COPYONLY)
  target_sources(tigerclaw_core PRIVATE "${claw_dir}/${unit}.cpp")
endforeach()

# 同路径、同大小、保留时间戳的原子替换也会换 inode。旧会话还持有映射时，
# 新会话不能命中上游仅按路径（模型另加大小和时间戳）建立的弱缓存。
function(replace_claw variable before after)
  string(FIND "${${variable}}" "${before}" position)
  if(position EQUAL -1)
    message(FATAL_ERROR "Unsupported Tigcitr ${variable} revision: ${before}")
  endif()
  string(REPLACE "${before}" "${after}" updated "${${variable}}")
  set(${variable} "${updated}" PARENT_SCOPE)
endfunction()
set(dict_src "${TIGCITR_ENGINE}/Dictionary.cpp")
if(APPLE)
  configure_file("${CMAKE_CURRENT_LIST_DIR}/../src/file_stamp.hpp"
    "${claw_dir}/file_stamp.hpp" COPYONLY)
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${dict_src}")
  file(READ "${dict_src}" dictionary)
  replace_claw(dictionary "std::map<std::filesystem::path, std::weak_ptr<const Dictionary>>"
    "std::map<std::pair<std::filesystem::path, FileStamp>, std::weak_ptr<const Dictionary>>")
  replace_claw(dictionary "auto found = cache.find(canonical);"
    "const auto key = std::make_pair(canonical, fileStamp(canonical)); auto found = cache.find(key);")
  replace_claw(dictionary "cache[canonical] = dictionary;" "cache[key] = dictionary;")
  file(CONFIGURE OUTPUT "${claw_dir}/Dictionary.cpp"
    CONTENT "#include \"file_stamp.hpp\"\n${dictionary}" @ONLY)
else()
  configure_file("${dict_src}" "${claw_dir}/Dictionary.cpp" COPYONLY)
endif()
target_sources(tigerclaw_core PRIVATE "${claw_dir}/Dictionary.cpp")

# macOS 先检查每一阶的桶目录，再提示系统预读已通过边界检查的索引。
# 保留上游逐条校验，其他平台仍编译原文件。
set(fivegram_src "${TIGCITR_ENGINE}/SentenceFivegram.cpp")
if(APPLE)
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${fivegram_src}")
  file(READ "${fivegram_src}" fivegram)
  replace_claw(fivegram "std::uintmax_t,std::filesystem::file_time_type>" "FileStamp>")
  replace_claw(fivegram "std::filesystem::file_size(path),std::filesystem::last_write_time(path)"
    "fileStamp(path)")
  set(index_check "std::array<std::uint16_t,4> previous{};")
  string(FIND "${fivegram}" "${index_check}" position)
  if(position EQUAL -1)
    message(FATAL_ERROR "Unsupported Tigcitr SentenceFivegram revision")
  endif()
  string(REPLACE "${index_check}" [=[}
            prefetchIndexes(file, data, buckets[section], indexEntrySize);
            for (std::uint32_t bucket = 0; bucket < bucketCount; ++bucket) {
                const auto& m = buckets[section][bucket];
                if (!m.contexts) continue;
                std::array<std::uint16_t,4> previous{};]=] fivegram "${fivegram}")
  configure_file("${CMAKE_CURRENT_LIST_DIR}/../src/index_prefetch.hpp"
    "${claw_dir}/index_prefetch.hpp" COPYONLY)
  file(CONFIGURE OUTPUT "${claw_dir}/SentenceFivegram.cpp"
    CONTENT "#include \"file_stamp.hpp\"\n#include \"index_prefetch.hpp\"\n${fivegram}" @ONLY)
else()
  configure_file("${fivegram_src}" "${claw_dir}/SentenceFivegram.cpp" COPYONLY)
endif()
target_sources(tigerclaw_core PRIVATE "${claw_dir}/SentenceFivegram.cpp")

# 同一码长只需找到一条可用的记录。逐条保留词典验证和码长上限检查。
set(lexicon_src "${TIGCITR_ENGINE}/SentenceLexicon.cpp")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${lexicon_src}")
file(READ "${lexicon_src}" lexicon)
set(check_length "if(hasAllowed(entry))lengths.insert(static_cast<int>(entry.key.size()));")
string(FIND "${lexicon}" "${check_length}" position)
if(position EQUAL -1)
  message(FATAL_ERROR "Unsupported Tigcitr SentenceLexicon revision")
endif()
string(REPLACE "${check_length}" [=[const int length = static_cast<int>(entry.key.size());
        if (!lengths.count(length) && hasAllowed(entry)) lengths.insert(length);]=] lexicon "${lexicon}")
file(CONFIGURE OUTPUT "${claw_dir}/SentenceLexicon.cpp" CONTENT "${lexicon}" @ONLY)
target_sources(tigerclaw_core PRIVATE "${claw_dir}/SentenceLexicon.cpp")

# 同步 Rime 模式下在 decode 完成后再评估最新提前上屏证据，
# 保留 append 时的空码顶屏和显式选重路径。
set(session_src "${TIGCITR_ENGINE}/SentenceSession.cpp")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${session_src}")
file(READ "${session_src}" source)
set(previous "return tryAutoCommit(enabled,minimumRetained,queries);")
string(FIND "${source}" "${previous}" position)
if(position EQUAL -1)
  message(FATAL_ERROR "Unsupported Tigcitr SentenceSession revision")
endif()
string(REPLACE "${previous}" "return {};" synchronous "${source}")
file(CONFIGURE OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/RimeSession.cpp"
  CONTENT "${synchronous}" @ONLY)
target_sources(tigerclaw_core PRIVATE "${CMAKE_CURRENT_BINARY_DIR}/RimeSession.cpp")
target_include_directories(tigerclaw_core PUBLIC "${claw_dir}")
